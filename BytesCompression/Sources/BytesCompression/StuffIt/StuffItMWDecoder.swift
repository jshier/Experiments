public import Bytes

// StuffIt's method 8 ("MW"): Miller and Wegman's LZW variant, whose new entries join the last two strings rather than
// adding one byte.
//
// Codes are read least significant bit first, 9 bits wide to start. A block starts with a byte code (below 256). Each
// further code below the next entry's number `n` is a string, and makes entry `n`: the previous code's string followed
// by this one's (so the first, 256, is the first two strings); once `n` reaches the next power of two, codes widen by
// a bit. A code equal to `n` ends the block (the next starts afresh at 9 bits); one above it ends the stream. The
// fork's stated size also ends it, as it does in StuffIt's readers.
//
// Strings double at most with each entry, so they aren't stored or measured: each code is expanded with a stack of the
// codes still to write (an entry's second half, pushed while walking down its first), which also carries a string
// longer than the output's room to the next call.
//
// Written from the format as XADMaster 1.10.8's `XADStuffItOldHandles.m` reads it (format knowledge; the code is this
// module's own), checked against the corpus's CRC-16s.

/// StuffIt's method 8 decoder ("MW", Miller–Wegman LZW), for one fork's compressed data at a time.
///
/// Start each fork with ``reset(decodedSize:)``, then push its compressed bytes through ``transform(_:into:flush:)``.
/// The stream ends at the stated size or its end code, with or without `.finish`; an end code before the stated size
/// finishes short, for the container's size and CRC checks to judge.
///
/// **Limits.** A block of more than 65,280 entries (codes over 16 bits, which StuffIt never writes: it starts a new
/// block by 14) throws ``BytesError/invalidValue``.
///
/// Made once and reused: its memory (256 KiB: the entries and the expansion stack) is allocated at creation, and
/// decoding allocates nothing; all input given is consumed (partial codes are kept).
public struct StuffItMWDecoder: ~Copyable {
    /// One past the largest entry: 16-bit codes.
    static var tableLimit: Int { 1 << 16 }

    enum Layout {
        /// Each entry's code (`dictionary[n]`); entry `n`'s string is `dictionary[n - 1]`'s then `dictionary[n]`'s.
        static let dictionary = 0
        static let stack = 2 * StuffItMWDecoder.tableLimit
        static let size = stack + 2 * StuffItMWDecoder.tableLimit
    }

    /// The decoder's state between calls.
    struct State {
        var bits: UInt64 = 0
        var bitCount = 0
        var codeBits = 9
        /// The next entry's number; 0 before a block's first code.
        var next = 0
        /// Codes still to write, the next on top.
        var stackCount = 0
        var produced = 0
        var ended = false
    }

    let workspace = CodecWorkspace(byteCount: Layout.size, zeroed: false)
    var state = State()
    var decodedSize = 0
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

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
        state = State()
        isFinished = decodedSize == 0
    }

    /// Decodes as much of `input` as it can into `output`: ``transform(_:into:flush:)`` with `.none`.
    ///
    /// - Parameters:
    ///   - input: Compressed data; all of it is consumed unless the output fills or the stream ends.
    ///   - output: Receives the fork's bytes.
    /// - Returns: What was consumed and produced, and why it returned: ``TransformStatus/finished`` at the stated size
    ///   or the end code.
    /// - Throws: ``BytesError/invalidValue`` for a code above the entries made, or a block of too many entries.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        if isFinished { return TransformProgress(consumed: 0, produced: 0, status: .finished) }
        let dictionary = unsafe workspace.pointer(Layout.dictionary, as: UInt16.self)
        let stack = unsafe workspace.pointer(Layout.stack, as: UInt16.self)
        var state = state
        let room = decodedSize &- state.produced
        let (consumed, written) = try unsafe LZBuffers.with(input, &output, byteCount: min(room, output.freeCapacity)) {
            input, count, output, capacity throws(BytesError) -> ((Int, Int), Int) in
            let result = try unsafe Self.decode(&state, input, count, output, capacity, dictionary: dictionary, stack: stack)
            return (result, result.1)
        }
        self.state = state
        let status: TransformStatus
        if state.produced == decodedSize || (state.ended && state.stackCount == 0) {
            isFinished = true
            status = .finished
        } else {
            status = state.stackCount > 0 || output.freeCapacity == 0 ? .needsOutput : .needsInput
        }
        return TransformProgress(consumed: consumed, produced: written, status: status)
    }

    /// Writes stacked codes' strings and decodes codes until the output's room or the input runs out or the stream
    /// ends.
    ///
    /// - Returns: The input consumed and the bytes written.
    @unsafe @inline(never)
    static func decode(
        _ stateInOut: inout State, _ input: UnsafeRawPointer, _ count: Int, _ output: UnsafeMutableRawPointer, _ capacity: Int,
        dictionary: UnsafeMutablePointer<UInt16>, stack: UnsafeMutablePointer<UInt16>
    ) throws(BytesError) -> (Int, Int) {
        // Unsafe: input loads, entry and stack accesses, output stores. Safe: loads below `count` (8-byte ones with 8
        // left); entries are written below `tableLimit` and read below `next` (every code is checked below it, and an
        // entry holds an earlier code); the stack holds at most one code per entry (each pushed code is an entry's
        // second half on the walk down a different, smaller entry); stores below `capacity`.
        var state = stateInOut
        defer { stateInOut = state }
        var position = 0
        var op = 0
        var bits = state.bits
        var bitCount = state.bitCount
        defer {
            state.bits = bits
            state.bitCount = bitCount
            state.produced &+= op
        }
        while true {
            // The stacked strings first.
            while state.stackCount > 0 {
                guard op < capacity else { return (position, op) }
                state.stackCount &-= 1
                var code = Int(unsafe stack[state.stackCount])
                while code >= 256 {
                    unsafe stack[state.stackCount] = dictionary[code]
                    state.stackCount &+= 1
                    code = Int(unsafe dictionary[code &- 1])
                }
                unsafe output.storeBytes(of: UInt8(truncatingIfNeeded: code), toByteOffset: op, as: UInt8.self)
                op &+= 1
            }
            if state.ended || op == capacity { return (position, op) }
            if bitCount < state.codeBits {
                if likely(count &- position >= 8) {
                    bits |= UInt64(littleEndian: unsafe input.loadUnaligned(fromByteOffset: position, as: UInt64.self)) &<< UInt64(bitCount)
                    position &+= (63 &- bitCount) &>> 3
                    bitCount |= 56
                } else {
                    while bitCount <= 56, position < count {
                        bits |= UInt64(unsafe input.load(fromByteOffset: position, as: UInt8.self)) &<< UInt64(bitCount)
                        bitCount &+= 8
                        position &+= 1
                    }
                    if bitCount < state.codeBits { return (position, op) }
                }
            }
            let code = Int(truncatingIfNeeded: bits & (1 &<< UInt64(state.codeBits) &- 1))
            bits &>>= UInt64(state.codeBits)
            bitCount &-= state.codeBits
            if unlikely(state.next == 0) {
                // A block's first code: a byte, a clear (another block), or the end.
                if code < 256 {
                    unsafe dictionary[255] = UInt16(truncatingIfNeeded: code)
                    state.next = 256
                } else {
                    if code > 256 { state.ended = true }
                    continue
                }
            } else if likely(code < state.next) {
                guard state.next < tableLimit else { throw .invalidValue }
                unsafe dictionary[state.next] = UInt16(truncatingIfNeeded: code)
                state.next &+= 1
                if state.next & (state.next &- 1) == 0 { state.codeBits &+= 1 }
            } else {
                // The next entry's number ends the block; anything above it, the stream.
                if code == state.next {
                    state.next = 0
                    state.codeBits = 9
                } else {
                    state.ended = true
                }
                continue
            }
            unsafe stack[state.stackCount] = UInt16(truncatingIfNeeded: code)
            state.stackCount &+= 1
        }
    }
}

extension StuffItMWDecoder: @unchecked Sendable {}

extension StuffItMWDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream.
    public typealias Failure = BytesError

    /// 1: partial codes are kept, so all input given is consumed.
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
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        let progress = try decompress(input, into: &output)
        if flush == .finish && progress.status == .needsInput { throw .insufficientData }
        return progress
    }
}

extension StuffItMWDecoder: ResettableByteTransform {}
