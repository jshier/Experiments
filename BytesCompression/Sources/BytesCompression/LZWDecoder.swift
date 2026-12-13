package import Bytes

/// A decoder for compress(1)'s LZW: `.Z` files, as `uncompress` and `gzip -d` read them.
///
/// ```swift
/// var decoder = LZWDecoder()
/// let progress = try decoder.decompress(input, into: &output)   // a piece at a time
/// ```
///
/// A `.Z` file is a 3-byte header (`1F 9D`, then the largest code width, 9 through 16, in the low 5 bits, and block
/// mode in the top bit) and codes packed from the low bit up. Codes start 9 bits wide and widen by one each time the
/// next new entry wouldn't fit, up to the header's width; in block mode, code 256 clears the table and starts again at 9
/// bits. Codes come in groups of eight (as many bytes as the width): when the width changes, and after a clear, the
/// rest of the current group is padding, skipped (compress wrote its whole group buffer; ncompress, BSD's `zopen`, and
/// gzip's `unlzw` skip it). The stream has no end marker or checksum: it ends with the input, bits short of a code
/// being padding.
///
/// The table keeps each code's prefix code, last byte, first byte, and length, so a string is written back to front
/// straight into the output, one dependent load per byte. A string that doesn't fit the room left is written to a
/// 64 KiB side buffer and delivered from there. Everything is made at creation (448 KiB); decoding allocates nothing.
@safe
package struct LZWDecoder: ~Copyable {
    /// The most unconsumed input a call needs to make progress: 1, since partial codes and headers are kept.
    package static var maximumUnitByteCount: Int { 1 }

    /// The header's magic, `1F 9D`, as a little-endian `UInt16`.
    static var magic: UInt16 { 0x9D1F }

    /// The decoder's state between calls: the header, the bit buffer, and the table's progress.
    struct State {
        /// Header bytes read so far (3 when it's done).
        var headerCount = 0
        var maximumBits = 16
        var blockMode = true
        /// One past the last code the table may hold: `1 << maximumBits`.
        var tableLimit = 1 << 16
        /// Unread bits, low bit first. Bits above `bitCount` are either zero or the bytes that follow (refills OR the
        /// same bytes in again).
        var bits: UInt64 = 0
        var bitCount = 0
        var codeBits = 9
        /// The largest code the current width holds before it widens.
        var maximumCode = 511
        /// The next entry the table makes.
        var nextCode = 257
        /// The last code read: the prefix of the next entry; -1 before the first.
        var previous = -1
        /// Codes read since the current group started (only its value modulo 8 matters).
        var groupCodes = 0
        /// Padding bytes still to skip from a group cut short.
        var skipBytes = 0
        /// The stream may end before its first code (headerless streams, which have no header to require one).
        var endsEmpty = false
        /// The stream's stated size (it ends there), or -1 for none; and the bytes delivered.
        var statedSize = -1
        var delivered = 0
    }

    private var state = State()
    /// The table, its lengths, and the side buffer: one allocation.
    private let workspace: CodecWorkspace
    /// The undelivered part of a string written to the side buffer.
    private var pendingStart = 0
    private var pendingEnd = 0
    /// The last call consumed all its input at a code's end and delivered everything: the stream may end here.
    package private(set) var isFinished = false

    static var entriesOffset: Int { 0 } // 65,536 4-byte entries
    static var lengthsOffset: Int { 262_144 } // 65,536 2-byte lengths
    static var pendingOffset: Int { 393_216 } // 65,536 bytes: the longest string is 65,281
    static var workspaceSize: Int { 393_216 + 65_536 }

    /// Creates a decoder, making its table (the 256 single-byte codes filled in).
    package init() {
        workspace = CodecWorkspace(byteCount: Self.workspaceSize, zeroed: false)
        // Unsafe: the table's first 256 entries and lengths. Safe: within the workspace's layout.
        let entries = unsafe workspace.pointer(Self.entriesOffset, as: UInt32.self)
        let lengths = unsafe workspace.pointer(Self.lengthsOffset, as: UInt16.self)
        for byte in 0..<256 {
            let value = UInt32(byte)
            unsafe entries[byte] = value &<< 16 | value &<< 24
            unsafe lengths[byte] = 1
        }
    }

    /// Starts a new stream with the last stream's parameters (a `.Z` header, or the last headerless parameters), keeping
    /// the table's memory.
    package mutating func reset() {
        state = state.endsEmpty
            ? Self.headerless(maximumBits: state.maximumBits, blockMode: state.blockMode, statedSize: state.statedSize) : State()
        pendingStart = 0
        pendingEnd = 0
        isFinished = false
    }

    /// Starts a headerless stream: codes from the first byte, with the parameters a `.Z` header would give. StuffIt's
    /// method 2 is 14 bits in block mode, its size stated. The stream may be empty (no codes at all: nothing decoded,
    /// `.finished`). With a size, the stream ends there (with or without `.finish`; input ending before it is cut short);
    /// without one, with the input, as a `.Z` stream does.
    ///
    /// - Parameters:
    ///   - maximumBits: The widest code, 9 through 16.
    ///   - blockMode: Whether code 256 clears the table.
    ///   - decodedSize: The decoded size, if stated.
    /// - Precondition: `maximumBits` is 9 through 16; `decodedSize` isn't negative.
    package mutating func reset(maximumBits: Int, blockMode: Bool, decodedSize: Int? = nil) {
        precondition((9...16).contains(maximumBits), "LZW codes are 9 through 16 bits wide")
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        state = Self.headerless(maximumBits: maximumBits, blockMode: blockMode, statedSize: decodedSize ?? -1)
        pendingStart = 0
        pendingEnd = 0
        isFinished = false
    }

    /// Decodes as much of `input` as it can, appending to `output`.
    ///
    /// The stream has no end of its own: once the header and the first code are read, a call that consumes all its
    /// input and delivers all its output reports ``TransformStatus/finished``, and more input continues the same stream
    /// (``isFinished`` says whether the last call ended so).
    ///
    /// - Parameters:
    ///   - input: The next compressed bytes. All of them are consumed (partial codes are kept).
    ///   - output: Where to append decoded bytes.
    /// - Returns: What was consumed and produced: ``TransformStatus/needsOutput`` while decoded bytes wait for room,
    ///   ``TransformStatus/needsInput`` until the header and the first code are in.
    /// - Throws: ``BytesError/invalidValue`` for a header other than compress's or a code the table doesn't hold yet;
    ///   ``BytesError/unsupported`` for a code width over 16 bits.
    package mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        isFinished = false
        let pending = unsafe workspace.pointer(Self.pendingOffset)
        let entries = unsafe workspace.pointer(Self.entriesOffset, as: UInt32.self)
        let lengths = unsafe workspace.pointer(Self.lengthsOffset, as: UInt16.self)
        var state = state
        var room: Int?
        if state.statedSize >= 0 {
            // Output stops at the stated size.
            let left = state.statedSize &- state.delivered
            if left == 0 {
                isFinished = true
                return TransformProgress(consumed: 0, produced: 0, status: .finished)
            }
            room = min(left, output.freeCapacity)
        }
        var pendingStart = pendingStart
        var pendingEnd = pendingEnd
        let (consumed, produced) = try unsafe LZBuffers.with(input, &output, byteCount: room) { input, count, output, capacity throws(BytesError) -> ((Int, Int), Int) in
            var position = 0
            var written = 0
            // Unsafe: copies out of the side buffer and header loads. Safe: `pendingStart..<pendingEnd` is within it,
            // and at most `capacity` bytes go to the output; header bytes are read below `count`.
            if pendingStart < pendingEnd {
                let delivered = min(pendingEnd &- pendingStart, capacity)
                unsafe LZCopy.exact(output, pending + pendingStart, delivered)
                pendingStart &+= delivered
                written = delivered
                if pendingStart < pendingEnd { return ((0, written), written) }
            }
            while state.headerCount < 3, position < count {
                try Self.readHeader(&state, unsafe input.load(fromByteOffset: position, as: UInt8.self))
                position &+= 1
            }
            guard state.headerCount == 3 else { return ((position, written), written) }
            let (read, decoded, held) = try unsafe Self.decode(
                &state, input: input + position, count: count &- position, output: output + written, capacity: capacity &- written,
                entries: entries, lengths: lengths, pending: pending
            )
            pendingStart = decoded.pendingStart
            pendingEnd = held
            return ((position &+ read, written &+ decoded.produced), written &+ decoded.produced)
        }
        state.delivered &+= produced
        self.state = state
        self.pendingStart = pendingStart
        self.pendingEnd = pendingEnd
        let status: TransformStatus
        if state.delivered == state.statedSize {
            // What's past the stated size is never delivered.
            status = .finished
            isFinished = true
        } else if pendingStart < pendingEnd {
            status = .needsOutput
        } else if state.statedSize >= 0 || (state.previous < 0 && !state.endsEmpty) {
            // Short of the stated size; or before the first code, where a `.Z` stream can't end (compress writes nothing
            // at all for empty input, and `uncompress` and `gzip -d` refuse a header alone).
            status = .needsInput
        } else {
            status = .finished
            isFinished = true
        }
        return TransformProgress(consumed: consumed, produced: produced, status: status)
    }

    /// Decodes a whole stream, from its header to the input's end, into `output`'s free capacity.
    ///
    /// - Returns: The input consumed: all of it.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientCapacity`` if `output` has too little room;
    ///   ``BytesError/insufficientData`` for input shorter than the header and a first code.
    mutating func decompressAll(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> Int {
        reset()
        let progress = try decompress(input, into: &output)
        switch progress.status {
        case .finished: return progress.consumed
        case .needsOutput: throw .insufficientCapacity
        case .needsInput: throw .insufficientData
        }
    }

    /// Reads header byte `state.headerCount`.
    static func readHeader(_ state: inout State, _ byte: UInt8) throws(BytesError) {
        switch state.headerCount {
        case 0: guard byte == 0x1F else { throw .invalidValue }
        case 1: guard byte == 0x9D else { throw .invalidValue }
        default:
            // Bits 5 and 6 are unused: gzip warns and decodes, BSD's `zopen` ignores them.
            let bits = Int(byte & 0x1F)
            guard bits <= 16 else { throw .unsupported } // A wider code than any compress writes.
            guard bits >= 9 else { throw .invalidValue }
            state.maximumBits = bits
            state.blockMode = byte & 0x80 != 0
            state.tableLimit = 1 &<< bits
            state.nextCode = state.blockMode ? 257 : 256
        }
        state.headerCount &+= 1
    }

    /// A headerless stream's starting state: the header read, as if it had said `maximumBits` and `blockMode`.
    static func headerless(maximumBits: Int, blockMode: Bool, statedSize: Int) -> State {
        var state = State()
        state.headerCount = 3
        state.maximumBits = maximumBits
        state.blockMode = blockMode
        state.tableLimit = 1 &<< maximumBits
        state.nextCode = blockMode ? 257 : 256
        state.endsEmpty = true
        state.statedSize = statedSize
        return state
    }

    /// Ends the current group: the rest of its codes at the current width are padding.
    @inline(__always)
    static func endGroup(_ state: inout State) {
        let used = state.groupCodes & 7
        state.groupCodes = 0
        guard used != 0 else { return }
        let skip = (8 &- used) &* state.codeBits
        if skip < state.bitCount {
            state.bits &>>= UInt64(skip)
            state.bitCount &-= skip
        } else {
            // The group ends on a byte boundary (it started on one and is whole bytes long), so what's left past the
            // buffered bits is whole bytes.
            state.skipBytes = (skip &- state.bitCount) &>> 3
            state.bits = 0
            state.bitCount = 0
        }
    }

    /// Decodes codes from `input` until it runs out (bits short of a code are kept), writing strings to `output` until
    /// one doesn't fit, which goes to `pending`.
    ///
    /// - Returns: The input consumed; the bytes written and where the side buffer's undelivered bytes start; and where
    ///   they end (0 when nothing waits there).
    @inline(never)
    static func decode(
        _ stateInOut: inout State, input: UnsafeRawPointer, count: Int, output: UnsafeMutableRawPointer, capacity: Int,
        entries: UnsafeMutablePointer<UInt32>, lengths: UnsafeMutablePointer<UInt16>, pending: UnsafeMutableRawPointer
    ) throws(BytesError) -> (Int, (produced: Int, pendingStart: Int), Int) {
        // Unsafe: loads from the input, the table's entries, and stores to the output and side buffer. Safe: loads are
        // below `count` (8-byte loads only with 8 bytes left); codes index the table only once checked to be below
        // `nextCode` (its filled entries), and each entry's prefix is an earlier filled entry; a string's `length`
        // bytes are written only where that many fit (the output's room, or the side buffer, which holds the longest).
        var state = stateInOut
        var position = 0
        var op = 0
        defer { stateInOut = state }
        while true {
            if unlikely(state.skipBytes > 0) {
                let skipped = min(state.skipBytes, count &- position)
                position &+= skipped
                state.skipBytes &-= skipped
                if state.skipBytes > 0 { return (position, (op, 0), 0) }
            }
            if unlikely(state.nextCode > state.maximumCode) {
                // The next entry needs a wider code: the rest of the group is padding.
                endGroup(&state)
                state.codeBits &+= 1
                state.maximumCode = state.codeBits == state.maximumBits ? state.tableLimit : (1 &<< state.codeBits) &- 1
                continue
            }
            if state.bitCount < state.codeBits {
                if likely(count &- position >= 8) {
                    state.bits |= UInt64(littleEndian: unsafe input.loadUnaligned(fromByteOffset: position, as: UInt64.self)) &<< UInt64(state.bitCount)
                    position &+= (63 &- state.bitCount) &>> 3
                    state.bitCount |= 56
                } else {
                    while state.bitCount <= 56, position < count {
                        state.bits |= UInt64(unsafe input.load(fromByteOffset: position, as: UInt8.self)) &<< UInt64(state.bitCount)
                        state.bitCount &+= 8
                        position &+= 1
                    }
                    if state.bitCount < state.codeBits { return (position, (op, 0), 0) }
                }
            }
            let code = Int(truncatingIfNeeded: state.bits & (1 &<< UInt64(state.codeBits) &- 1))
            state.bits &>>= UInt64(state.codeBits)
            state.bitCount &-= state.codeBits
            state.groupCodes &+= 1

            if unlikely(state.previous < 0) {
                // The first code is a byte.
                guard code < 256 else { throw .invalidValue }
                state.previous = code
                if op < capacity {
                    unsafe (output + op).storeBytes(of: UInt8(truncatingIfNeeded: code), as: UInt8.self)
                    op &+= 1
                    continue
                }
                unsafe pending.storeBytes(of: UInt8(truncatingIfNeeded: code), as: UInt8.self)
                return (position, (op, 0), 1)
            }
            if unlikely(code == 256 && state.blockMode) {
                // Clear: the table starts again, and so does the width, after the group's padding.
                state.nextCode = 256
                endGroup(&state)
                state.codeBits = 9
                state.maximumCode = 511
                continue
            }
            let previousEntry = unsafe entries[state.previous]
            let first: UInt32
            if likely(code < state.nextCode) {
                first = unsafe entries[code] &>> 24
            } else {
                // The string being defined (KwKwK): the previous string and its own first byte.
                guard code == state.nextCode, state.nextCode < state.tableLimit else { throw .invalidValue }
                first = previousEntry &>> 24
            }
            if state.nextCode < state.tableLimit {
                unsafe entries[state.nextCode] = UInt32(truncatingIfNeeded: state.previous) | first &<< 16 | previousEntry & 0xFF00_0000
                unsafe lengths[state.nextCode] = lengths[state.previous] &+ 1
                state.nextCode &+= 1
            }
            state.previous = code

            // The string, back to front.
            let length = Int(unsafe lengths[code])
            let target: UnsafeMutableRawPointer
            let fits = length <= capacity &- op
            if likely(fits) {
                unsafe target = output + op
            } else {
                unsafe target = pending
            }
            var index = length
            var link = code
            repeat {
                index &-= 1
                let entry = unsafe entries[link]
                unsafe (target + index).storeBytes(of: UInt8(truncatingIfNeeded: entry &>> 16), as: UInt8.self)
                link = Int(truncatingIfNeeded: entry & 0xFFFF)
            } while index > 0
            if likely(fits) {
                op &+= length
                continue
            }
            // Delivered as far as it fits; the rest waits.
            let delivered = capacity &- op
            unsafe LZCopy.exact(output + op, pending, delivered)
            return (position, (op &+ delivered, delivered), length)
        }
    }
}

extension LZWDecoder: ByteTransform, ResettableByteTransform {
    package typealias Failure = BytesError

    /// Decodes as ``decompress(_:into:)`` does: at `.finish`, a header or first code cut short throws
    /// ``BytesError/insufficientData``; before it, the stream's possible end reads as ``TransformStatus/needsInput``.
    package mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        var progress = try decompress(input, into: &output)
        if flush == .finish {
            if progress.status == .needsInput { throw .insufficientData }
        } else if progress.status == .finished && state.statedSize < 0 {
            // Without a stated size, more input would continue the stream.
            progress.status = .needsInput
        }
        return progress
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension LZWDecoder: @unchecked Sendable {}
