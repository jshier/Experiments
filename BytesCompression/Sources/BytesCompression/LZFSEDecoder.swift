public import Bytes

/// An LZFSE decoder: the format Compression writes for `COMPRESSION_LZFSE`, and Apple Archive's `pbze` blocks.
///
/// ```swift
/// var decoder = LZFSEDecoder()
/// let consumed = try decoder.decompressAll(stream, into: &output)   // through the `bvx$` end marker
/// ```
///
/// An LZFSE stream is a series of blocks, each starting with a 4-byte magic: `bvx2` (LZFSE with compressed
/// frequency tables) and `bvx1` (with plain ones), `bvxn` (LZVN, see ``LZVNDecoder``), `bvx-` (stored), and
/// `bvx$` (the end). An LZFSE block holds up to 40,000 literals, coded with four interleaved FSE (tANS) states,
/// and up to 10,000 matches, each a literal length, a match length, and a distance (or 0 for the previous
/// one), FSE-coded with extra bits. Both bitstreams are read backward. Matches may reach back into earlier
/// blocks.
///
/// Decoding follows the reference decoder (github.com/lzfse/lzfse): a block's literals are decoded into a
/// buffer first, then its matches are decoded and executed one at a time, copying 16 bytes at a time while
/// there's room past them in the output, and exactly near its end. The decoder's tables and literal buffer
/// (48 KB) are allocated once, at creation; decoding allocates nothing. Malformed input throws; it never reads
/// or writes outside the buffers.
@safe
public struct LZFSEDecoder: ~Copyable {
    var workspace = LZFSEWorkspace()

    /// Creates a decoder, allocating its tables and literal buffer.
    public init() {}

    /// Decodes an LZFSE stream, from its first block through its `bvx$` end marker, into `output`'s free
    /// capacity.
    ///
    /// Every call starts a new stream: nothing carries over from earlier calls but the decoder's memory.
    ///
    /// - Parameters:
    ///   - input: The stream, at its start. Bytes after its end marker are left alone.
    ///   - output: Where to append the decoded bytes; it needs room for all of them. Bytes of its free capacity
    ///     past them may be overwritten.
    /// - Returns: The number of input bytes decoded, through the end marker.
    /// - Throws: ``BytesError/insufficientData`` if the input ends early; ``BytesError/insufficientCapacity`` if
    ///   the output doesn't fit; ``BytesError/invalidValue`` for an unknown block magic or a corrupt block,
    ///   including one that doesn't decode to its stated size.
    public mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        let workspace = unsafe workspace.base
        return try unsafe LZBuffers.with(input, &output) { input, count, output, capacity throws(BytesError) -> (Int, Int) in
            try unsafe Self.decodeStream(input, count: count, output: output, capacity: capacity, workspace: workspace)
        }
    }

    /// Block magics, as little-endian integers.
    enum Magic {
        static var lzfseV2: UInt32 { 0x3278_7662 } // "bvx2"
        static var lzfseV1: UInt32 { 0x3178_7662 } // "bvx1"
        static var lzvn: UInt32 { 0x6E78_7662 } // "bvxn"
        static var stored: UInt32 { 0x2D78_7662 } // "bvx-"
        static var end: UInt32 { 0x2478_7662 } // "bvx$"
    }

    /// Decodes blocks from `input` into `output`.
    ///
    /// - Returns: The input consumed and the bytes written.
    static func decodeStream(
        _ input: UnsafeRawPointer, count: Int, output: UnsafeMutableRawPointer, capacity: Int,
        workspace: UnsafeMutableRawPointer
    ) throws(BytesError) -> (Int, Int) {
        var position = 0
        var end = 0
        // Unsafe: a span over the input, copies, and pointers into the buffers. Safe: the span is the input after
        // `position <= count`; each copy and pointer is preceded by a check that the input holds the bytes read and the
        // output has room for the bytes written.
        while true {
            let header = try AppleBlockHeader(unsafe RawSpan(_unsafeStart: input + position, byteCount: count &- position), family: .lzfse)
            switch header.kind {
            case .end:
                return (position &+ 4, end)
            case .lzfseV2, .lzfseV1:
                let header = try unsafe LZFSEBlockHeader(
                    input + position, available: count &- position, isV2: header.kind == .lzfseV2,
                    frequencies: workspace + LZFSEWorkspace.frequencies
                )
                guard header.decodedSize <= capacity &- end else { throw .insufficientCapacity }
                try unsafe decodeBlock(
                    header, at: input + position, base: output, output: output + end, outputLimit: output + capacity,
                    workspace: workspace
                )
                position &+= header.size
                end &+= header.decodedSize
            case .lzvn:
                let decoded = header.decodedSize
                let encoded = header.payloadSize
                position &+= 12
                guard encoded <= count &- position else { throw .insufficientData }
                guard decoded <= capacity &- end else { throw .insufficientCapacity }
                let inputEnd = unsafe input + (position &+ encoded)
                let outputEnd = unsafe output + (end &+ decoded)
                do throws(BytesError) {
                    let (reachedInput, reachedOutput) = try unsafe LZVNDecoder.decode(
                        input + position, inputEnd: inputEnd, inputLimit: input + count,
                        base: output, output: output + end, outputEnd: outputEnd, outputLimit: output + capacity
                    )
                    guard unsafe reachedInput == inputEnd && reachedOutput == outputEnd else { throw BytesError.invalidValue }
                } catch {
                    throw .invalidValue // The block disagrees with its header.
                }
                position &+= encoded
                end &+= decoded
            case .stored:
                let size = header.decodedSize
                position &+= 8
                guard size <= count &- position else { throw .insufficientData }
                guard size <= capacity &- end else { throw .insufficientCapacity }
                unsafe LZCopy.exact(output + end, input + position, size)
                position &+= size
                end &+= size
            case .lz4:
                preconditionFailure("Not an LZFSE block")
            }
        }
    }

    /// Decodes an LZFSE block whose header is `header`, at `block`, into `output`.
    @inline(never)
    static func decodeBlock(
        _ header: LZFSEBlockHeader, at block: UnsafeRawPointer, base: UnsafeMutableRawPointer,
        output: UnsafeMutableRawPointer, outputLimit: UnsafeMutableRawPointer, workspace: UnsafeMutableRawPointer
    ) throws(BytesError) {
        // Unsafe: the workspace's tables, and pointers to the block's parts. Safe: the header checked that the
        // input holds the block's header and payloads, and the caller that the output has room for its bytes.
        let frequencies = unsafe UnsafePointer((workspace + LZFSEWorkspace.frequencies).assumingMemoryBound(to: UInt16.self))
        let literalTable = unsafe (workspace + LZFSEWorkspace.literalTable).assumingMemoryBound(to: UInt32.self)
        let lTable = unsafe (workspace + LZFSEWorkspace.lTable).assumingMemoryBound(to: UInt64.self)
        let mTable = unsafe (workspace + LZFSEWorkspace.mTable).assumingMemoryBound(to: UInt64.self)
        let dTable = unsafe (workspace + LZFSEWorkspace.dTable).assumingMemoryBound(to: UInt64.self)
        unsafe LZFSETables.buildValueTable(
            states: 64, frequencies: frequencies, symbols: 20, extraBits: LZFSETables.lExtraBits, base: LZFSETables.lBase, into: lTable
        )
        unsafe LZFSETables.buildValueTable(
            states: 64, frequencies: frequencies + 20, symbols: 20, extraBits: LZFSETables.mExtraBits, base: LZFSETables.mBase, into: mTable
        )
        unsafe LZFSETables.buildValueTable(
            states: 256, frequencies: frequencies + 40, symbols: 64, extraBits: LZFSETables.dExtraBits, base: LZFSETables.dBase, into: dTable
        )
        unsafe LZFSETables.buildLiteralTable(frequencies: frequencies + 104, into: literalTable)

        let literalStream = unsafe block + header.headerSize
        let lmdStream = unsafe literalStream + header.literalPayloadSize
        let literals = unsafe (workspace + LZFSEWorkspace.literals).assumingMemoryBound(to: UInt8.self)
        try unsafe decodeLiterals(
            header, stream: literalStream, end: lmdStream, table: literalTable, into: literals
        )
        let outputEnd = unsafe output + header.decodedSize
        let reached = try unsafe executeMatches(
            header, stream: lmdStream, end: lmdStream + header.lmdPayloadSize,
            tables: (UnsafePointer(lTable), UnsafePointer(mTable), UnsafePointer(dTable)), literals: literals, literalEnd: literals + header.literalCount,
            base: base, output: output, outputEnd: outputEnd, outputLimit: outputLimit
        )
        guard unsafe reached == outputEnd else { throw .invalidValue }
    }

    /// Decodes the block's literals into `literals`: four interleaved FSE states over one backward bitstream,
    /// four literals per refill.
    @inline(never)
    static func decodeLiterals(
        _ header: LZFSEBlockHeader, stream: UnsafeRawPointer, end: UnsafeRawPointer,
        table: UnsafePointer<UInt32>, into literals: UnsafeMutablePointer<UInt8>
    ) throws(BytesError) {
        // Unsafe: table lookups, and stores into the literal buffer. Safe: states stay below 1024, the table's
        // size (the header checked the initial ones; the table's entries keep the next ones in range); the
        // literal count, rounded up to 4, is at most the buffer's 40,000.
        var bits = try unsafe LZFSEReverseBits(stream, end: end, padding: header.literalBits)
        var state0 = header.literalStates.0
        var state1 = header.literalStates.1
        var state2 = header.literalStates.2
        var state3 = header.literalStates.3
        var index = 0
        while index < header.literalCount {
            try bits.reload()
            let entry0 = unsafe table[state0]
            state0 = Int(truncatingIfNeeded: entry0 &>> 16) &+ bits.read(Int(truncatingIfNeeded: entry0 & 0xFF))
            let entry1 = unsafe table[state1]
            state1 = Int(truncatingIfNeeded: entry1 &>> 16) &+ bits.read(Int(truncatingIfNeeded: entry1 & 0xFF))
            let entry2 = unsafe table[state2]
            state2 = Int(truncatingIfNeeded: entry2 &>> 16) &+ bits.read(Int(truncatingIfNeeded: entry2 & 0xFF))
            let entry3 = unsafe table[state3]
            state3 = Int(truncatingIfNeeded: entry3 &>> 16) &+ bits.read(Int(truncatingIfNeeded: entry3 & 0xFF))
            let four = (entry0 &>> 8) & 0xFF | (entry1 & 0xFF00) | (entry2 & 0xFF00) &<< 8 | (entry3 & 0xFF00) &<< 16
            unsafe UnsafeMutableRawPointer(literals + index).storeBytes(of: four.littleEndian, as: UInt32.self)
            index &+= 4
        }
        guard bits.isValid else { throw .invalidValue }
    }

    /// Decodes the block's matches and executes each: its literals from `literals`, then its match.
    ///
    /// - Returns: Where the output ended.
    @inline(never)
    static func executeMatches(
        _ header: LZFSEBlockHeader, stream: UnsafeRawPointer, end: UnsafeRawPointer,
        tables: (UnsafePointer<UInt64>, UnsafePointer<UInt64>, UnsafePointer<UInt64>),
        literals: UnsafePointer<UInt8>, literalEnd: UnsafePointer<UInt8>,
        base: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer, outputEnd: UnsafeMutableRawPointer,
        outputLimit: UnsafeMutableRawPointer
    ) throws(BytesError) -> UnsafeMutableRawPointer {
        // Unsafe: table lookups, reads of the literal buffer, and copies into the output. Safe: states stay below
        // each table's size (as for literals); each sequence's literals are checked to end by `literalEnd`, and
        // the literal buffer has `LZCopy.overrun` bytes of slack past its 40,000; each sequence is checked to end
        // by `outputEnd`, and wild copies run only while `outputFast` leaves room for their overrun; matches start
        // at `base` or later (checked).
        var bits = try unsafe LZFSEReverseBits(stream, end: end, padding: header.lmdBits)
        let (lTable, mTable, dTable) = unsafe tables
        try bits.reload()
        // The next match's three entries, loaded as soon as their states are known, before anything is copied.
        var lEntry = unsafe lTable[header.lState], mEntry = unsafe mTable[header.mState], dEntry = unsafe dTable[header.dState]
        var literal = unsafe UnsafeRawPointer(literals)
        let literalEnd = unsafe UnsafeRawPointer(literalEnd)
        var op = unsafe output
        // As an offset from `output`, negative with less room than the overrun, so that no copy (not even an empty
        // one, which still moves 16 bytes) takes the fast path then (see `LZ4Decoder.decodeBlock`).
        let outputFast = unsafe min(outputEnd - output, (outputLimit - output) &- LZCopy.overrun)
        var distance = 0 // The previous distance: none yet, which no match may use.
        var remaining = header.matchCount
        while remaining > 0 {
            // L, M, and D take at most 14, 17, and 23 bits: one refill. (A shift takes the low 6 bits of its count: an entry's, where the number of bits is, or its
            // complement's, which are 63 less that.)
            let lValue = (bits.bits &>> 1) &>> ~lEntry, mBits = bits.bits &<< lEntry
            let mValue = (mBits &>> 1) &>> ~mEntry, dBits = mBits &<< mEntry
            let dValue = (dBits &>> 1) &>> ~dEntry
            bits.bits = dBits &<< dEntry
            bits.count &-= Int(truncatingIfNeeded: (lEntry &+ mEntry &+ dEntry) & 0xFF)
            let lExtra = lEntry &>> 8, mExtra = mEntry &>> 8, dExtra = dEntry &>> 8
            let literalLength = Int(truncatingIfNeeded: lEntry &>> 32 &+ lValue & ~(.max &<< lExtra))
            let matchLength = Int(truncatingIfNeeded: mEntry &>> 32 &+ mValue & ~(.max &<< mExtra))
            let newDistance = Int(truncatingIfNeeded: dEntry &>> 32 &+ dValue & ~(.max &<< dExtra))
            try bits.reload()
            lEntry = unsafe lTable[Int(truncatingIfNeeded: (lEntry &>> 16) & 0xFFFF &+ lValue &>> lExtra)]
            mEntry = unsafe mTable[Int(truncatingIfNeeded: (mEntry &>> 16) & 0xFFFF &+ mValue &>> mExtra)]
            dEntry = unsafe dTable[Int(truncatingIfNeeded: (dEntry &>> 16) & 0xFFFF &+ dValue &>> dExtra)]
            if newDistance != 0 { distance = newDistance }
            remaining &-= 1

            guard unsafe literalLength <= literalEnd - literal else { throw .invalidValue }
            // 1 through the bytes before the match: one unsigned comparison.
            guard unsafe UInt(bitPattern: distance &- 1) < UInt(bitPattern: op + literalLength - base) else {
                throw .invalidValue
            }
            if likely(unsafe literalLength &+ matchLength <= outputFast &- (op - output)) {
                unsafe LZCopy.wild(op, literal, literalLength)
                unsafe op += literalLength
                unsafe LZCopy.match(op, offset: distance, count: matchLength)
                unsafe op += matchLength
            } else {
                guard unsafe literalLength &+ matchLength <= outputEnd - op else { throw .invalidValue }
                unsafe LZCopy.exact(op, literal, literalLength)
                unsafe op += literalLength
                unsafe LZCopy.exactMatch(op, offset: distance, count: matchLength)
                unsafe op += matchLength
            }
            unsafe literal += literalLength
        }
        guard bits.isValid else { throw .invalidValue }
        return unsafe op
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LZFSEDecoder: @unchecked Sendable {}

/// An LZFSE block's header, `bvx1` or `bvx2`, read and checked.
struct LZFSEBlockHeader {
    /// The header's size: 772 bytes for `bvx1`, stated in the header for `bvx2`.
    var headerSize: Int
    var decodedSize: Int
    /// The literal count, rounded up to 4: the literal decoder writes them 4 at a time.
    var literalCount: Int
    var matchCount: Int
    var literalPayloadSize: Int
    var lmdPayloadSize: Int
    /// The padding bits at the end of each stream, 0 through 8 (the reference format's -bits).
    var literalBits: Int
    var lmdBits: Int
    var literalStates: (Int, Int, Int, Int)
    var lState: Int
    var mState: Int
    var dState: Int

    /// The whole block's size in the input.
    var size: Int { headerSize &+ literalPayloadSize &+ lmdPayloadSize }

    /// Reads the header at `block` (`available` bytes to the input's end), writing its 360 frequencies to
    /// `frequencies`, and checks it: the counts and states in range, the frequency tables' sums at most their
    /// state counts, and the payloads present.
    ///
    /// - Throws: ``BytesError/insufficientData`` if the input ends inside the block; ``BytesError/invalidValue``
    ///   for a header out of range.
    init(_ block: UnsafeRawPointer, available: Int, isV2: Bool, frequencies: UnsafeMutableRawPointer) throws(BytesError) {
        let table = unsafe frequencies.assumingMemoryBound(to: UInt16.self)
        // Unsafe: a span over the input's `available` bytes at `block`, and stores to the frequency table, which holds
        // 360 entries.
        let bytes = unsafe RawSpan(_unsafeStart: block, byteCount: available)
        var reader = LittleEndianBytesReader(bytes)
        if isV2 {
            guard available >= 32 else { throw .insufficientData }
            try reader.skip(byteCount: 4) // The magic.
            decodedSize = try Int(reader.read(UInt32.self))
            let v0 = try reader.read(UInt64.self)
            let v1 = try reader.read(UInt64.self)
            let v2 = try reader.read(UInt64.self)
            typealias V2 = AppleBlockHeader.V2
            literalCount = v0[V2.literalCount]
            literalPayloadSize = v0[V2.literalPayloadSize]
            matchCount = v0[V2.matchCount]
            literalBits = 7 &- v0[V2.literalBits]
            literalStates = (v1[V2.literalState(0)], v1[V2.literalState(1)], v1[V2.literalState(2)], v1[V2.literalState(3)])
            lmdPayloadSize = v1[V2.lmdPayloadSize]
            lmdBits = 7 &- v1[V2.lmdBits]
            headerSize = v2[V2.headerSize]
            lState = v2[V2.lState]
            mState = v2[V2.mState]
            dState = v2[V2.dState]
            guard headerSize >= 32 else { throw .invalidValue }
            guard headerSize <= available else { throw .insufficientData }
            try unsafe Self.decodeFrequencies(bytes.extracting(32..<headerSize), into: table)
        } else {
            headerSize = 772
            guard available >= headerSize else { throw .insufficientData }
            // Reads within the 772 bytes just checked: none throws.
            try reader.skip(byteCount: 4) // The magic.
            decodedSize = try Int(reader.read(UInt32.self))
            try reader.skip(byteCount: 4) // Unused.
            literalCount = try Int(reader.read(UInt32.self))
            matchCount = try Int(reader.read(UInt32.self))
            literalPayloadSize = try Int(reader.read(UInt32.self))
            lmdPayloadSize = try Int(reader.read(UInt32.self))
            literalBits = try -Int(reader.read(Int32.self))
            literalStates = try (Int(reader.read(UInt16.self)), Int(reader.read(UInt16.self)), Int(reader.read(UInt16.self)), Int(reader.read(UInt16.self)))
            lmdBits = try -Int(reader.read(Int32.self))
            lState = try Int(reader.read(UInt16.self))
            mState = try Int(reader.read(UInt16.self))
            dState = try Int(reader.read(UInt16.self))
            for index in 0..<360 {
                unsafe table[index] = try reader.read(UInt16.self)
            }
        }
        guard literalCount <= 40_000, matchCount <= 10_000,
              literalBits >= 0, literalBits <= 8, lmdBits >= 0, lmdBits <= 8,
              literalStates.0 < 1024, literalStates.1 < 1024, literalStates.2 < 1024, literalStates.3 < 1024,
              lState < 64, mState < 64, dState < 256
        else { throw .invalidValue }
        literalCount = (literalCount &+ 3) & ~3
        // No more than its literals and its matches' longest (M's largest value, 312 + 2^11 − 1): 23.6 MB at most, a
        // bound streaming's window relies on.
        guard decodedSize <= literalCount &+ matchCount &* 2_359,
              unsafe Self.sum(table, 20) <= 64, unsafe Self.sum(table + 20, 20) <= 64, unsafe Self.sum(table + 40, 64) <= 256,
              unsafe Self.sum(table + 104, 256) <= 1024
        else { throw .invalidValue }
        guard literalPayloadSize &+ lmdPayloadSize <= available &- headerSize else { throw .insufficientData }
    }

    private static func sum(_ table: UnsafeMutablePointer<UInt16>, _ count: Int) -> Int {
        var total = 0
        for index in 0..<count {
            // Unsafe: a read within the 360-entry table (the callers' ranges end by 360).
            total &+= Int(unsafe table[index])
        }
        return total
    }

    /// Decodes `bvx2`'s frequency tables: 360 values in a fixed prefix code read from the low bits up, which
    /// must end in the header's last byte. An empty table section means all zeros.
    private static func decodeFrequencies(_ bytes: RawSpan, into table: UnsafeMutablePointer<UInt16>) throws(BytesError) {
        if bytes.byteCount == 0 {
            // Unsafe: filling the 360-entry table.
            unsafe table.update(repeating: 0, count: 360)
            return
        }
        var bits = try BitBuffer(bytes, atBitPosition: 0, bitOrder: .leastSignificantFirst)
        for index in 0..<360 {
            bits.refill()
            // Codes, low bit first: x0 (value x), x01 (2 + x), xx011 (4 + xx), xxxx0111 (8 + xxxx), and
            // xxxxxxxxxx1111 (24 + xxxxxxxxxx).
            let next = bits.peek(bitCount: 14)
            let length: Int
            let value: UInt64
            if next & 1 == 0 {
                (length, value) = (2, next &>> 1 & 1)
            } else if next & 2 == 0 {
                (length, value) = (3, 2 &+ (next &>> 2 & 1))
            } else if next & 4 == 0 {
                (length, value) = (5, 4 &+ (next &>> 3 & 3))
            } else if next & 8 == 0 {
                (length, value) = (8, 8 &+ (next &>> 4 & 0xF))
            } else {
                (length, value) = (14, 24 &+ (next &>> 4 & 0x3FF))
            }
            bits.consume(bitCount: length)
            // A code running past the tables' bytes.
            guard !bits.isOverrun else { throw .invalidValue }
            // Unsafe: a store within the 360-entry table.
            unsafe table[index] = UInt16(truncatingIfNeeded: value)
        }
        // The codes end in the last byte.
        guard bytes.byteCount &* 8 &- bits.bitPosition < 8 else { throw .invalidValue }
    }
}

/// A backward bitstream: bytes are read from the end toward the start, bits from the most significant down.
/// The last byte's top `padding` bits (0 through 8) are zeros the encoder added.
///
/// The unread bits are at the top of `bits`, `count` of them; the bytes below `position` come next. A refill adds bits under the ones that are left, so what's read
/// next doesn't wait for its load, as it did when a refill loaded the 8 bytes around the place reached.
///
/// Reading past the stream's start is allowed into the bytes before it (the block's header, of at least 32 bytes, always there) and reported by ``isValid``;
/// refills that would go further throw.
@safe
struct LZFSEReverseBits {
    var bits: UInt64
    var count: Int
    var position: UnsafeRawPointer
    let start: UnsafeRawPointer

    /// Starts reading the stream from `start` to `end`, with at least 48 unread bits.
    ///
    /// - Precondition: The 16 bytes before `start` are readable.
    /// - Throws: ``BytesError/invalidValue`` if the padding bits aren't 0.
    @unsafe @inline(__always)
    init(_ start: UnsafeRawPointer, end: UnsafeRawPointer, padding: Int) throws(BytesError) {
        unsafe self.start = start
        unsafe position = end
        bits = 0
        count = 0
        try reload()
        // (A shift by 1, then by `63 − padding`: none by 64 for no padding.)
        guard (bits &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- padding) == 0 else { throw .invalidValue }
        _ = read(padding)
    }

    /// The next `count` bits, 0 through 56.
    @inline(__always)
    mutating func read(_ width: Int) -> Int {
        let value = (bits &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- width)
        bits &<<= UInt64(truncatingIfNeeded: width)
        count &-= width
        return Int(truncatingIfNeeded: value)
    }

    /// Adds bytes until at least 56 bits are unread.
    ///
    /// - Throws: ``BytesError/invalidValue`` if the stream was overrun: a valid one's position is at most 7 bytes before its start.
    @inline(__always)
    mutating func reload() throws(BytesError) {
        // Unsafe: an 8-byte load. Safe: at most 16 bytes before the stream's start, which are readable, and below its end.
        guard likely(unsafe position - start >= -8) else { throw .invalidValue }
        bits |= UInt64(littleEndian: unsafe (position - 8).loadUnaligned(as: UInt64.self)) &>> UInt64(truncatingIfNeeded: count)
        // The whole bytes that fit under the unread bits: `count` becomes 56 through 63.
        unsafe position -= (63 &- count) &>> 3
        count |= 56
    }

    /// Whether every bit read was in the stream.
    var isValid: Bool {
        // Unsafe: a distance between pointers into the input.
        unsafe (position - start) &* 8 &+ count >= 0
    }
}

/// The decoder's workspace: the FSE tables, frequencies, and literal buffer, one allocation made once.
@safe @usableFromInline
struct LZFSEWorkspace: ~Copyable {
    static var lTable: Int { 0 } // 64 8-byte entries
    static var mTable: Int { 512 } // 64 8-byte entries
    static var dTable: Int { 1024 } // 256 8-byte entries
    static var literalTable: Int { 3072 } // 1024 4-byte entries
    static var frequencies: Int { 7168 } // 360 2-byte values
    static var literals: Int { 7936 } // 40,000 literals and copies' slack
    static var size: Int { 7936 + 40_000 + 64 }

    /// The tables and frequencies are zeroed; the literal buffer isn't: `decodeLiterals` writes a block's literals
    /// (its count, rounded up to 4) before `executeMatches` reads them, and the wild copies that read past the count
    /// copy those bytes past the output's end, which later output overwrites (as in a caller's buffer).
    let memory: CodecWorkspace

    init() {
        memory = CodecWorkspace(byteCount: Self.size, zeroed: false)
        // Unsafe: zeroing the tables and frequencies. Safe: the first `literals` bytes of the allocation.
        unsafe memory.base.initializeMemory(as: UInt8.self, repeating: 0, count: Self.literals)
    }

    // Unsafe: the allocation's address. Safe: valid while the workspace (which owns it) lives.
    var base: UnsafeMutableRawPointer { unsafe memory.base }
}

/// LZFSE's FSE decoding tables and the L, M, and D symbols' extra bits and base values.
enum LZFSETables {
    static let lExtraBits: InlineArray<20, UInt8> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 5, 8]
    static let lBase: InlineArray<20, Int32> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 20, 28, 60]
    static let mExtraBits: InlineArray<20, UInt8> = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 5, 8, 11]
    static let mBase: InlineArray<20, Int32> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 24, 56, 312]
    static let dExtraBits: InlineArray<64, UInt8> = [
        0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7,
        8, 8, 8, 8, 9, 9, 9, 9, 10, 10, 10, 10, 11, 11, 11, 11, 12, 12, 12, 12, 13, 13, 13, 13, 14, 14, 14, 14, 15, 15, 15, 15,
    ]
    static let dBase: InlineArray<64, Int32> = [
        0, 1, 2, 3, 4, 6, 8, 10, 12, 16, 20, 24, 28, 36, 44, 52, 60, 76, 92, 108, 124, 156, 188, 220, 252, 316, 380, 444,
        508, 636, 764, 892, 1020, 1276, 1532, 1788, 2044, 2556, 3068, 3580, 4092, 5116, 6140, 7164, 8188, 10236, 12284,
        14332, 16380, 20476, 24572, 28668, 32764, 40956, 49148, 57340, 65532, 81916, 98300, 114684, 131068, 163836,
        196604, 229372,
    ]

    /// Fills a value decoder table of `states` entries (a power of 2) from `symbols` frequencies whose sum is at
    /// most `states`: each entry is the bits to read (state and extra bits) in bits 0–7, the extra bits in 8–15,
    /// the next state's base in 16–31, and the symbol's base value in 32–63. States no symbol has are zeros.
    ///
    /// The entries' next states stay below `states`, whatever bits are read: for each symbol of frequency `f`
    /// and shift `k` (so `states <= f << k < 2 * states`), its states' bases and bit counts cover `0..<states`.
    static func buildValueTable<let n: Int>(
        states: Int, frequencies: UnsafePointer<UInt16>, symbols: Int, extraBits: InlineArray<n, UInt8>,
        base: InlineArray<n, Int32>, into table: UnsafeMutablePointer<UInt64>
    ) {
        // Unsafe: reads of `symbols` frequencies, and writes of `states` entries. Safe: the frequencies sum to at
        // most `states` (the header checked), so the writes stay within the table.
        var index = 0
        let leading = UInt32(states).leadingZeroBitCount
        for symbol in 0..<symbols {
            let frequency = Int(unsafe frequencies[symbol])
            if frequency == 0 { continue }
            let k = UInt32(frequency).leadingZeroBitCount &- leading
            let j0 = (2 &* states) &>> k &- frequency
            let extra = UInt64(extraBits[symbol])
            let value = UInt64(UInt32(bitPattern: base[symbol])) &<< 32 | extra &<< 8
            for j in 0..<frequency {
                let entry: UInt64 = if j < j0 {
                    value | UInt64((frequency &+ j) &<< k &- states) &<< 16 | (UInt64(k) &+ extra)
                } else {
                    value | UInt64((j &- j0) &<< (k &- 1)) &<< 16 | (UInt64(k &- 1) &+ extra)
                }
                unsafe table[index] = entry
                index &+= 1
            }
        }
        while index < states {
            unsafe table[index] = 0
            index &+= 1
        }
    }

    /// Fills the literal decoder table, 1024 entries, from 256 frequencies whose sum is at most 1024: each entry
    /// is the bits to read in bits 0–7, the symbol in 8–15, and the next state's base in 16–31.
    static func buildLiteralTable(frequencies: UnsafePointer<UInt16>, into table: UnsafeMutablePointer<UInt32>) {
        // Unsafe: as `buildValueTable`.
        let states = 1024
        var index = 0
        let leading = UInt32(states).leadingZeroBitCount
        for symbol in 0..<256 {
            let frequency = Int(unsafe frequencies[symbol])
            if frequency == 0 { continue }
            let k = UInt32(frequency).leadingZeroBitCount &- leading
            let j0 = (2 &* states) &>> k &- frequency
            let value = UInt32(symbol) &<< 8
            for j in 0..<frequency {
                let entry: UInt32 = if j < j0 {
                    value | UInt32((frequency &+ j) &<< k &- states) &<< 16 | UInt32(k)
                } else {
                    value | UInt32((j &- j0) &<< (k &- 1)) &<< 16 | UInt32(k &- 1)
                }
                unsafe table[index] = entry
                index &+= 1
            }
        }
        while index < states {
            unsafe table[index] = 0
            index &+= 1
        }
    }
}
