public import Bytes

/// A DEFLATE encoder for messages: what WebSocket's permessage-deflate (RFC 7692) sends. Each message becomes raw DEFLATE
/// blocks ended by a sync flush, without the flush's last four bytes, `00 00 FF FF` (RFC 7692, 7.2.1).
///
/// ```swift
/// var encoder = DeflateMessageEncoder(level: 1, windowBits: 15, keepsHistory: true)
/// // `output` has room for `DeflateMessageEncoder.maximumCompressedByteCount(forByteCount: message.byteCount)` bytes.
/// try encoder.compress(message, into: &output)                       // a whole message
///
/// try encoder.compress(piece, into: &output, flush: .none)           // one in pieces: a fragment each
/// try encoder.compress(lastPiece, into: &output)
/// ```
///
/// With history kept ("context takeover"), a message's matches reach into the messages before it, and a connection needs
/// an encoder of its own. Without, every message stands alone, and one encoder serves any number of connections in turn.
///
/// Output goes straight into the caller's room, which must hold the bound: nothing is staged, and nothing waits but the
/// last partial byte of a message still in pieces.
///
/// ## Memory
///
/// Everything is allocated when a message first needs it, and kept: 32 KB of match finder; 20 KB of sequences and codes, for
/// messages over 100 bytes; and where history is needed (it's kept, or a message comes in pieces), a window of 2^`windowBits` bytes
/// and 8 KB of room. That's 92 KB with the largest window. ``releaseMemory()`` lets go of all of it at any time between
/// messages: the next message starts with an empty window, which no decoder minds.
@safe
public struct DeflateMessageEncoder: ~Copyable, @unchecked Sendable {
    // Unchecked: the buffers are owned, and only written with exclusive access.

    /// Whether a message's matches may reach into the messages before it.
    public let keepsHistory: Bool

    private var compressor: MessageCompressor

    /// The history, then room for a piece of a message: only with ``keepsHistory``, or for a message in pieces.
    private var window = StagingBuffer(count: 1)
    private var windowEnd = 0

    /// A message has begun and not ended.
    private var isInMessage = false
    /// The last partial byte of a message in pieces.
    private var pendingBits: UInt64 = 0
    private var pendingBitCount = 0

    /// Room in the window after the history.
    static var windowRoom: Int { 8 << 10 }

    /// Creates an encoder. It allocates its memory with the first message.
    ///
    /// - Parameters:
    ///   - level: 1 (fastest) through 3: more candidates tried for each match, and at 3 a look at the next position before
    ///     one is taken.
    ///   - windowBits: The window's size as a power of two, 8 through 15: RFC 7692's `server_max_window_bits` or
    ///     `client_max_window_bits`, whichever limits this end. No match reaches further back.
    ///   - keepsHistory: Whether matches may reach into earlier messages: `false` with `server_no_context_takeover` or
    ///     `client_no_context_takeover`, whichever is about this end.
    /// - Precondition: Both numbers are in range.
    public init(level: Int = 1, windowBits: Int = 15, keepsHistory: Bool = true) {
        precondition(level >= 1 && level <= 3, "A message encoder's levels are 1 through 3")
        precondition(windowBits >= 8 && windowBits <= 15, "A DEFLATE window has 8 through 15 bits")
        self.keepsHistory = keepsHistory
        compressor = MessageCompressor(level: level, windowSize: 1 &<< windowBits, keepsHistory: keepsHistory)
    }

    /// The compression level, 1 through 3.
    public var level: Int { compressor.level }

    /// The window's size as a power of two.
    public var windowBits: Int { compressor.windowSize.trailingZeroBitCount }

    /// The memory it holds now, in bytes, besides its own few words.
    public var allocatedByteCount: Int { compressor.allocatedByteCount &+ window.count }

    /// The room ``compress(_:into:flush:)`` needs for a piece of a message: more than it ever writes for one.
    ///
    /// - Parameter byteCount: The piece's size.
    public static func maximumCompressedByteCount(forByteCount byteCount: Int) -> Int {
        // A stored block costs 6 bytes, and all blocks but a few are of 8 KB and more; a small piece may take 9 bits a byte
        // before it's written again, stored; the flush takes 6 bytes, and a bit writer's last store 8.
        byteCount &+ byteCount &>> 10 &+ 96
    }

    /// Forgets the history and any unfinished message, keeping the memory.
    public mutating func reset() {
        compressor.forgetHistory()
        windowEnd = 0
        isInMessage = false
        pendingBits = 0
        pendingBitCount = 0
    }

    /// Gives back the memory, for a connection that has been quiet for a while: the next message allocates it again and
    /// starts with an empty window.
    ///
    /// - Precondition: No message is unfinished.
    public mutating func releaseMemory() {
        precondition(!isInMessage, "Releasing an encoder's memory within a message")
        reset()
        compressor.releaseMemory()
        window = StagingBuffer(count: 1)
    }

    // MARK: - Compressing

    /// Compresses a message, or the next piece of one, appending to `output`.
    ///
    /// All of `input` is used, and all of its output but a partial byte is there when it returns. A message's output may be
    /// cut into frames anywhere.
    ///
    /// - Parameters:
    ///   - input: The message, or a piece of it.
    ///   - output: Where to append the compressed bytes.
    ///   - flush: `.finish` for a whole message or its last piece; `.none` when more of it follows; `.flush` when more
    ///     follows and the receiver should be able to decompress everything up to here.
    /// - Throws: ``BytesError/insufficientCapacity`` if `output` has less room than
    ///   ``maximumCompressedByteCount(forByteCount:)`` of `input`'s size: nothing has changed then.
    public mutating func compress(
        _ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush = .finish
    ) throws(BytesError) {
        let bound = Self.maximumCompressedByteCount(forByteCount: input.byteCount)
        guard output.freeCapacity >= bound else { throw .insufficientCapacity }
        if !isInMessage && !keepsHistory {
            compressor.forgetHistory()
            windowEnd = 0
        }
        output.withFreeCapacity(byteCount: bound) { room, written in
            var bits = MessageBitWriter(room, bits: pendingBits, count: pendingBitCount)
            if input.byteCount > 0 {
                if keepsHistory || isInMessage || flush != .finish {
                    compressThroughWindow(input, into: &room, &bits)
                } else {
                    // The message is all the history there is: searched where it lies.
                    compressor.compress(input, from: 0, to: input.byteCount, into: &room, &bits)
                }
            }
            // The flush's header: an empty stored block's three zero bits, and zeros to the byte's end. An empty message is
            // this byte alone (RFC 7692, 7.2.3.6).
            if flush != .none { bits.addFlushHeader(into: &room) }
            if flush == .flush {
                // Its lengths, which at a message's end are the four bytes that aren't sent.
                bits.add(0xFFFF_0000, bitCount: 32)
                bits.flush(into: &room)
            }
            isInMessage = flush != .finish
            pendingBits = bits.bits
            pendingBitCount = bits.count
            written = bits.offset
        }
    }

    /// Compresses `input` as what follows the window's bytes, and leaves its end there.
    private mutating func compressThroughWindow(_ input: RawSpan, into room: inout MutableRawSpan, _ bits: inout MessageBitWriter) {
        let windowSize = compressor.windowSize
        if window.count == 1 { window = StagingBuffer(count: windowSize &+ Self.windowRoom) }
        let total = input.byteCount
        // A long piece is its own history once a window of it has gone by: from there it's searched where it lies.
        let copied = total >= windowSize &+ Self.windowRoom ? windowSize : total
        var offset = 0
        while offset < copied {
            let left = copied &- offset
            if window.count &- windowEnd < min(left, Self.windowRoom) {
                var span = window.mutableSpan
                span.copyBytes(within: (windowEnd &- windowSize)..<windowEnd, toByteOffset: 0)
                windowEnd = windowSize
            }
            let count = min(left, window.count &- windowEnd)
            var span = window.mutableSpan
            span.copyBytes(from: input.extracting(offset..<(offset &+ count)), toByteOffset: windowEnd)
            compressor.compress(window.span.bytes, from: windowEnd, to: windowEnd &+ count, into: &room, &bits)
            windowEnd &+= count
            offset &+= count
        }
        if copied < total {
            compressor.compress(input, from: copied, to: total, into: &room, &bits)
            var span = window.mutableSpan
            span.copyBytes(from: input.extracting((total &- windowSize)...), toByteOffset: 0)
            windowEnd = windowSize
        }
    }
}

/// Bits waiting for their bytes, and where those go: `BitWriter`'s registers without its span, so that they stay in
/// registers from one function to the next, and with whole words of bits, which eight literals of the fixed code are.
///
/// Unchecked: every store is of 8 bytes at ``offset``, within the room `DeflateMessageEncoder` checked for its bound.
struct MessageBitWriter {
    var bits: UInt64
    var count: Int
    var offset = 0

    init(_: borrowing MutableRawSpan, bits: UInt64, count: Int) {
        self.bits = bits
        self.count = count
    }

    /// The position of the next bit.
    var bitPosition: Int { offset &<< 3 &+ count }

    /// Adds the low `bitCount` bits of `value`, whose others are 0. Up to 56 bits between flushes.
    @inline(__always)
    mutating func add(_ value: UInt64, bitCount: Int) {
        bits |= value &<< UInt64(truncatingIfNeeded: count)
        count &+= bitCount
    }

    /// Stores the whole bytes; up to 7 bits stay.
    @inline(__always)
    mutating func flush(into room: inout MutableRawSpan) {
        // Unsafe: an unchecked store. Safe: see the type's comment.
        unsafe room.storeBytes(of: bits.littleEndian, toUncheckedByteOffset: offset, as: UInt64.self)
        offset &+= count &>> 3
        bits &>>= UInt64(truncatingIfNeeded: count & 56)
        count &= 7
    }

    /// Adds 64 bits after a flush, storing 8 bytes.
    @inline(__always)
    mutating func addWord(_ word: UInt64, into room: inout MutableRawSpan) {
        // Unsafe and safe as `flush`'s.
        unsafe room.storeBytes(of: (bits | word &<< UInt64(truncatingIfNeeded: count)).littleEndian, toUncheckedByteOffset: offset, as: UInt64.self)
        offset &+= 8
        // The word's bits that didn't fit: none when nothing was pending (two shifts, since one by 64 would be by 0).
        bits = (word &>> 1) &>> UInt64(truncatingIfNeeded: 63 &- count)
    }

    /// Adds a stored block's header, not final, and zeros to the byte's end.
    @inline(__always)
    mutating func addFlushHeader(into room: inout MutableRawSpan) {
        count = (count &+ 3 &+ 7) & ~7
        flush(into: &room)
    }
}
