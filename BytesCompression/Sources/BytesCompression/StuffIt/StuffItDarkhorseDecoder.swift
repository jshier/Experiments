public import Bytes

// StuffIt X's compression 2 ("Darkhorse"): LZSS through a carry-less range coder (32 bits, no low: renormalized a
// byte at a time to keep the range at 2^24 or more) with adaptive bit weights of 12 bits, each moving 1/32 toward the
// bit it codes. A stream starts with the window's exponent (below 20 means 2^20), one skipped byte, and the coder's
// first 4 bytes, big-endian. Then, at each position:
//
// - A flag (weight by position mod 4): 0 is a literal, its 8 bits (most significant first) in a tree of weights per
//   the previous byte's high nibble; after a match, while the bits agree with the byte that would have followed the
//   match, from a second tree that also keys on that byte's bit.
// - Else a second flag: 0 is a new match: its length (a bit, then 4 bits from a tree per position mod 4 for 2–17, or 8
//   bits for 18–273; 273 ends the stream), then its distance: a 6-bit slot from a tree per length (2, 3, 4, 5+), and
//   the slot's extra bits (up to 5 from trees per slot; past slot 13, plain bits and 4 low bits from one tree). The
//   distance goes to the front of the last four.
// - Else a repeat: one of the last four distances (moved to the front), with a length as above; or the last
//   distance's single byte.
//
// Distances count from 1 back; a window of zeros precedes the stream. Written from the format as XADMaster 1.10.8's
// `XADStuffItXDarkhorseHandle.m` reads it (format knowledge; the code is this module's own), checked against the
// streams' CRC-32s.

/// StuffIt X's compression 2 decoder ("Darkhorse"), for one data stream at a time.
///
/// Start each stream with ``reset(decodedSize:)``, then push its bytes (its blocks' contents, in order, without the
/// container's P2 sizes; the window's exponent first) through ``transform(_:into:flush:)``.
///
/// The stream ends itself (its end code); with a size, output stops there, as StuffIt X's readers stop. A stream
/// ending first finishes short, for the container to judge. The container checks its CRC-32 (after undoing any
/// preprocessing).
///
/// **Memory.** About 92 KiB at creation (65 KiB of staged input and 27 KiB of weights); the window when the first
/// stream needing it starts: the stream's window (2^20 bytes or more), or less when the stream's stated size is
/// smaller, kept for later streams. Decoding allocates nothing else.
public struct StuffItDarkhorseDecoder: ~Copyable {
    // MARK: Layout

    /// The weights (`UInt16`, 12 bits), by index.
    enum Layout {
        static let flag = 0 // 4, by position mod 4
        static let matchFlag = 4
        static let repeatFlag = 5
        static let repeatSecond = 6
        static let repeatThird = 7
        static let repeatFirst = 8 // 4, by position mod 4
        static let lengthFlag = 12
        static let shortLength = 16 // 4 × 16
        static let longLength = shortLength + 4 * 16 // 256
        static let slot = longLength + 256 // 4 × 64
        static let distance = slot + 4 * 64 // 10 × 32
        static let lowBits = distance + 10 * 32 // 16
        static let literal = lowBits + 16 // 16 × 256
        static let guided = literal + 16 * 256 // 16 × 256 × 2
        static let count = guided + 16 * 256 * 2
        /// The trial step's log of weights changed (`UInt32`: index and old value), after the weights.
        static let log = (count * 2 + 63) & ~63
        static let logEntries = 64
        static let byteCount = log + logEntries * 4
    }

    /// Where the stream is.
    enum Phase: UInt8 {
        /// The window's exponent and the coder's first bytes.
        case header
        /// Matches and literals.
        case decoding
        /// The end code or the stated size was reached: what's left goes out.
        case ended
    }

    /// The decoding state kept in registers across steps.
    struct State {
        var code: UInt32 = 0
        var range: UInt32 = .max
        /// The next byte in the staged input.
        var input = 0
        /// The stream position: bytes decoded.
        var position = 0
        /// The last four distances (minus 1), most recent first.
        var distances: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        /// The byte that followed the last match's source (a literal's guide), or -1 after a literal.
        var next = -1
    }

    /// The most bytes a step decodes.
    static var longestMatch: Int { 273 }
    /// Distances past this (minus 1) can't be coded: a larger one is corrupt input.
    static var largestDistance: UInt32 { 0x3FFF_FFFF }

    // MARK: State

    let workspace = CodecWorkspace(byteCount: Layout.byteCount, zeroed: true)
    var staging = StuffItXStaging()
    var window = GrowableWorkspace()
    /// The window in use: a power of two, its mask.
    var windowMask = 0
    /// The stream's own window when the one in use is smaller (a stream shorter than its window), else 0.
    var statedWindow = 0
    /// The window's bytes at its start an earlier stream wrote (the rest are zeros).
    var written = 0
    /// A call threw: later ones throw too, until a reset (the failing call's state mustn't be used).
    var failed = false
    var state = State()
    var phase = Phase.header
    /// Stream bytes delivered.
    var delivered = 0
    var decodedSize: Int?
    /// The largest window a stream may ask for.
    public let maximumWindowSize: Int
    /// Everything is decoded and delivered.
    public private(set) var isFinished = false

    /// Creates a decoder, allocating its fixed memory (about 92 KiB); a stream's window comes when it starts.
    ///
    /// - Parameter maximumWindowSize: The largest window a stream may ask for (2^20 to 2^30; streams ask for 2^20 or
    ///   more): larger ones throw ``BytesError/limitExceeded`` before anything is allocated for them.
    /// - Precondition: `maximumWindowSize` isn't negative.
    public init(maximumWindowSize: Int = 1 << 30) {
        precondition(maximumWindowSize >= 0, "A negative window limit")
        self.maximumWindowSize = maximumWindowSize
    }

    /// Starts a new stream of `decodedSize` bytes, or of unknown size (ended by its end code).
    ///
    /// - Parameter decodedSize: The stream's size, as its element states it; `nil` if unknown.
    /// - Precondition: `decodedSize` isn't negative.
    public mutating func reset(decodedSize: Int?) {
        precondition((decodedSize ?? 0) >= 0, "A negative size")
        self.decodedSize = decodedSize
        reset()
    }

    /// Starts a new stream with the last stream's size, allocating nothing.
    public mutating func reset() {
        staging.reset()
        state = State()
        phase = decodedSize == 0 ? .ended : .header
        delivered = 0
        isFinished = false
        failed = false
    }

    /// The end of the bytes to deliver: the stream's size, or what's decoded.
    var end: Int {
        min(state.position, decodedSize ?? .max)
    }

    // MARK: Decoding

    /// Decodes as much of `input` (the stream's next bytes) as it can into `output`, the input not ended:
    /// ``transform(_:into:flush:)`` with `.none`.
    ///
    /// A call given input or room makes progress unless it returns ``TransformStatus/needsInput`` with all of `input`
    /// consumed (staged).
    ///
    /// - Parameters:
    ///   - input: Compressed data; what isn't consumed must be passed again.
    ///   - output: Receives the stream's bytes.
    /// - Returns: What was consumed (staged) and produced, and why it returned.
    /// - Throws: ``BytesError/invalidValue`` for a malformed stream; ``BytesError/limitExceeded`` for a window past
    ///   ``maximumWindowSize``.
    public mutating func decompress(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        try decode(input, inputEnded: false, into: &output)
    }

    /// ``decompress(_:into:)`` with `input` ending the stream: ``transform(_:into:flush:)``'s `.finish`.
    ///
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` for a stream cut short.
    @usableFromInline
    mutating func finish(_ input: RawSpan, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let progress = try decode(input, inputEnded: true, into: &output)
        guard progress.status != .needsInput else { throw .insufficientData }
        return progress
    }

    /// Decodes until the input or the output runs out or the stream ends; after a failure, throws
    /// ``BytesError/invalidValue`` until a reset.
    mutating func decode(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        guard !failed else { throw .invalidValue }
        do throws(BytesError) {
            return try decodeUnlatched(input, inputEnded: inputEnded, into: &output)
        } catch {
            failed = true
            throw error
        }
    }

    /// ``decode(_:inputEnded:into:)`` without the failure latch.
    mutating func decodeUnlatched(_ input: RawSpan, inputEnded: Bool, into output: inout OutputRawSpan) throws(BytesError) -> TransformProgress {
        let before = output.byteCount
        var consumed = 0
        let status = try unsafe LZBuffers.with(input, &output) { _, _, out, capacity throws(BytesError) -> (TransformStatus, Int) in
            var written = 0
            while true {
                // Unsafe: the output's free capacity. Safe: `written` is at most `capacity`.
                written &+= unsafe deliver(into: out.assumingMemoryBound(to: UInt8.self) + written, room: capacity &- written)
                let pending = end &- delivered
                if phase == .ended && pending == 0 {
                    isFinished = true
                    return (.finished, written)
                }
                if pending > 0 && written == capacity { return (.needsOutput, written) }
                consumed &+= staging.stage(input.extracting(droppingFirst: consumed))
                staging.ended = inputEnded && consumed == input.byteCount
                var needsInput: Bool = if phase == .header {
                    try !readHeader()
                } else {
                    false
                }
                if phase == .decoding {
                    needsInput = try decodeSteps()
                }
                if needsInput && end == delivered {
                    if consumed < input.byteCount { continue }
                    if staging.ended { throw .insufficientData }
                    return (.needsInput, written)
                }
            }
        }
        return TransformProgress(consumed: consumed, produced: output.byteCount &- before, status: status)
    }

    /// Copies decoded bytes out of the window.
    ///
    /// - Returns: The bytes copied, at most `room`.
    @unsafe
    mutating func deliver(into out: UnsafeMutablePointer<UInt8>, room: Int) -> Int {
        let count = min(end &- delivered, room)
        guard count > 0, let window = unsafe window.base else { return 0 }
        let start = delivered & windowMask
        let first = min(count, windowMask &+ 1 &- start)
        // Unsafe: copying the window's decoded bytes out. Safe: `start..<start + first` is in the window, the rest
        // from its start; `count` fits in the room.
        unsafe out.initialize(from: window.assumingMemoryBound(to: UInt8.self) + start, count: first)
        unsafe (out + first).initialize(from: window.assumingMemoryBound(to: UInt8.self), count: count &- first)
        delivered &+= count
        return count
    }

    /// The window's exponent, a skipped byte, and the coder's first 4 bytes: `false` if not all staged yet.
    ///
    /// - Throws: ``BytesError/invalidValue`` for an exponent past 30, ``BytesError/limitExceeded`` for a window past
    ///   ``maximumWindowSize``, ``BytesError/insufficientData`` for a stream ending in its header.
    mutating func readHeader() throws(BytesError) -> Bool {
        guard staging.count &- staging.position >= 6 else {
            if staging.ended { throw .insufficientData }
            return false
        }
        let exponent = Int(staging.byte())
        guard exponent <= 30 else { throw .invalidValue }
        let windowSize = 1 << max(exponent, 20)
        guard windowSize <= maximumWindowSize else { throw .limitExceeded }
        // A stream shorter than its window gets one just larger than what its steps can write (its size and a match),
        // down to 64 KiB, never wrapped; a match reaching before the stream's start reads what the stream's own window
        // would hold there (`copyBeforeStart`).
        var size = windowSize
        if let decodedSize, decodedSize < windowSize &- Self.longestMatch {
            let reach = decodedSize &+ Self.longestMatch
            size = min(windowSize, max(1 << 16, 1 << (Int.bitWidth &- reach.leadingZeroBitCount)))
        }
        statedWindow = size < windowSize ? windowSize : 0
        // New memory comes zeroed (mapped pages untouched: a large window costs only what the stream writes); reused
        // memory has what an earlier stream wrote cleared.
        if size > window.byteCount { written = 0 }
        window.reserve(size, zeroed: true)
        // Unsafe: zeroing what was written. Safe: `written` is at most the window's size.
        unsafe window.base!.initializeMemory(as: UInt8.self, repeating: 0, count: min(written, window.byteCount))
        written = 0
        windowMask = size &- 1
        _ = staging.byte()
        state = State()
        state.code = staging.bigEndian32()
        // Unsafe: the weights. Safe: `Layout.count` of them in the workspace.
        unsafe workspace.pointer(0, as: UInt16.self).initialize(repeating: 0x800, count: Layout.count)
        phase = .decoding
        return true
    }

    /// Decodes steps until the stream ends, the window holds as much as it can before delivering, or the next step
    /// could need input not yet staged (`true`).
    ///
    /// - Throws: ``BytesError/invalidValue`` for corrupt input; ``BytesError/insufficientData`` for a step reading
    ///   past the input's end.
    mutating func decodeSteps() throws(BytesError) -> Bool {
        // Unsafe: the memory steps use. Safe: the workspace's weights and log, the staged input, the window (reserved
        // in the header).
        let memory = unsafe Memory(
            weights: workspace.pointer(0, as: UInt16.self), log: workspace.pointer(Layout.log, as: UInt32.self),
            staging: UnsafePointer(staging.base), staged: staging.count, window: window.base!.assumingMemoryBound(to: UInt8.self),
            mask: windowMask, statedWindow: statedWindow
        )
        var state = state
        state.input = staging.position
        let stagedCount = staging.count
        // Steps stop at the size; each writes at most `longestMatch` bytes into the window, past what's undelivered.
        let limit = decodedSize ?? .max
        let full = delivered &+ windowMask &+ 1 &- Self.longestMatch
        var ended = false
        defer {
            self.state = state
            staging.position = state.input
            written = max(written, min(state.position, windowMask &+ 1))
            if ended || state.position >= limit { phase = .ended }
        }
        var none = NoLog()
        while state.position < limit && state.position <= full && state.input &+ StuffItXStaging.lookahead <= stagedCount {
            if try unsafe Self.step(&state, memory, &none) {
                ended = true
                return false
            }
        }
        if state.position >= limit || state.position > full { return false }
        if staging.ended {
            while state.position < limit && state.position <= full {
                let isEnd: Bool
                do throws(BytesError) {
                    isEnd = try unsafe Self.step(&state, memory, &none)
                } catch {
                    if state.input > stagedCount { throw .insufficientData }
                    throw error
                }
                guard state.input <= stagedCount else { throw .insufficientData }
                if isEnd {
                    ended = true
                    return false
                }
            }
            return false
        }
        // Near the staged input's end: a step at a time on trial, undone if it reads past what's staged.
        var log = unsafe TrialLog(entries: memory.log)
        while state.position < limit && state.position <= full {
            let before = state
            unsafe log.count = 0
            var isEnd = false
            var overran = false
            do throws(BytesError) {
                isEnd = try unsafe Self.step(&state, memory, &log, trial: true)
                overran = state.input > stagedCount
            } catch {
                guard state.input > stagedCount else { throw error }
                overran = true
            }
            if overran {
                unsafe log.undo(memory.weights)
                state = before
                return true
            }
            if isEnd {
                ended = true
                return false
            }
        }
        return false
    }

    // MARK: Steps

    /// The memory a step uses.
    @unsafe
    struct Memory {
        let weights: UnsafeMutablePointer<UInt16>
        let log: UnsafeMutablePointer<UInt32>
        let staging: UnsafePointer<UInt8>
        /// The staged bytes: a trial step reading past them writes nothing.
        let staged: Int
        let window: UnsafeMutablePointer<UInt8>
        let mask: Int
        /// The stream's own window when the one in use is smaller, else 0.
        let statedWindow: Int
    }

    /// Where a step's weight changes go: nowhere, or a log to undo them.
    protocol WeightLog {
        mutating func record(_ index: Int, _ old: UInt32)
    }

    struct NoLog: WeightLog {
        @inline(__always)
        mutating func record(_: Int, _: UInt32) {}
    }

    @unsafe
    struct TrialLog: WeightLog {
        let entries: UnsafeMutablePointer<UInt32>
        var count = 0

        @inline(__always)
        mutating func record(_ index: Int, _ old: UInt32) {
            // Unsafe: an entry of the log. Safe: a step codes at most 32 weighted bits, the log holds 64.
            unsafe entries[count] = UInt32(truncatingIfNeeded: index) &<< 16 | old
            unsafe count &+= 1
        }

        /// Restores the weights changed, last first.
        func undo(_ weights: UnsafeMutablePointer<UInt16>) {
            var index = unsafe count
            while index > 0 {
                index &-= 1
                // Unsafe: a logged entry and the weight it names. Safe: entries below `count`, indices of weights.
                let entry = unsafe entries[index]
                unsafe weights[Int(entry &>> 16)] = UInt16(truncatingIfNeeded: entry)
            }
        }
    }

    /// Renormalizes: bytes in until the range is 2^24 or more (a bit's range is never 0: weights stay within
    /// 31–4065, so it keeps at least 2^17 of 2^24).
    @unsafe @inline(__always)
    static func normalize(_ state: inout State, _ staging: UnsafePointer<UInt8>) {
        while state.range < 1 << 24 {
            // Unsafe: a staged byte or the zeros after. Safe: a step reads within the staging's slack.
            state.code = state.code &<< 8 | UInt32(unsafe staging[state.input])
            state.input &+= 1
            state.range &<<= 8
        }
    }

    /// A bit from weight `index`, which moves 1/32 toward it.
    @unsafe @inline(__always)
    static func bit(_ state: inout State, _ index: Int, _ memory: Memory, _ log: inout some WeightLog) -> Int {
        // Unsafe: the weight's load and update. Safe: the callers' indices are in the layout.
        let weight = UInt32(unsafe memory.weights[index])
        log.record(index, weight)
        let threshold = (state.range &>> 12) &* weight
        let bit: Int
        if state.code < threshold {
            bit = 0
            state.range = threshold
            unsafe memory.weights[index] = UInt16(truncatingIfNeeded: weight &+ (0x1000 &- weight) &>> 5)
        } else {
            bit = 1
            state.range &-= threshold
            state.code &-= threshold
            unsafe memory.weights[index] = UInt16(truncatingIfNeeded: weight &- weight &>> 5)
        }
        unsafe normalize(&state, memory.staging)
        return bit
    }

    /// A bit of even odds: the code's count in half the range (2 or more only in corrupt input).
    @unsafe @inline(__always)
    static func plainBit(_ state: inout State, _ staging: UnsafePointer<UInt8>) -> UInt32 {
        state.range &>>= 1
        let count = state.code / state.range
        if count != 0 { state.code &-= state.range }
        unsafe normalize(&state, staging)
        return count
    }

    /// `bits` bits, most significant first, from a tree of weights at `base` (indexed from 1).
    @unsafe @inline(__always)
    static func tree(_ state: inout State, _ base: Int, bits: Int, _ memory: Memory, _ log: inout some WeightLog) -> Int {
        var value = 1
        for _ in 0..<bits {
            value = unsafe value &<< 1 | bit(&state, base &+ value, memory, &log)
        }
        return value &- 1 &<< bits
    }

    /// A length less 2: 0–15 from the position's short tree, or 16–271 from the long one.
    @unsafe @inline(__always)
    static func length(_ state: inout State, _ memory: Memory, _ log: inout some WeightLog) -> Int {
        if unsafe bit(&state, Layout.lengthFlag, memory, &log) == 0 {
            return unsafe tree(&state, Layout.shortLength &+ (state.position & 3) &* 16, bits: 4, memory, &log)
        }
        return unsafe tree(&state, Layout.longLength, bits: 8, memory, &log) &+ 16
    }

    /// A slot's base distance and extra bits (slots 60–63 are 0 and none).
    static let slotBase: InlineArray<64, UInt32> = [
        0, 1, 2, 3, 4, 6, 8, 0xC, 0x10, 0x18, 0x20, 0x30, 0x40, 0x60, 0x80, 0xC0, 0x100, 0x180, 0x200, 0x300, 0x400, 0x600,
        0x800, 0xC00, 0x1000, 0x1800, 0x2000, 0x3000, 0x4000, 0x6000, 0x8000, 0xC000, 0x10000, 0x18000, 0x20000, 0x30000,
        0x40000, 0x60000, 0x80000, 0xC0000, 0x10_0000, 0x18_0000, 0x20_0000, 0x30_0000, 0x40_0000, 0x60_0000, 0x80_0000,
        0xC0_0000, 0x100_0000, 0x180_0000, 0x200_0000, 0x300_0000, 0x400_0000, 0x600_0000, 0x800_0000, 0xC00_0000,
        0x1000_0000, 0x1800_0000, 0x2000_0000, 0x3000_0000, 0, 0, 0, 0,
    ]

    /// A distance less 1 for a match of `length`.
    @unsafe @inline(__always)
    static func distance(_ state: inout State, length: Int, _ memory: Memory, _ log: inout some WeightLog) -> UInt32 {
        let slot = unsafe tree(&state, Layout.slot &+ min(length &- 2, 3) &* 64, bits: 6, memory, &log)
        if slot < 4 { return UInt32(truncatingIfNeeded: slot) }
        // Slots 4–59 have (slot - 2) / 2 extra bits.
        let bits = slot < 60 ? (slot &- 2) &>> 1 : 0
        let base = slotBase[slot]
        if slot < 14 {
            let extra = unsafe tree(&state, Layout.distance &+ (slot &- 4) &* 32, bits: bits, memory, &log)
            return base &+ UInt32(truncatingIfNeeded: extra)
        }
        var high: UInt32 = 0
        var place = bits &- 1
        while place >= 4 {
            high |= unsafe plainBit(&state, memory.staging) &<< UInt32(truncatingIfNeeded: place)
            place &-= 1
        }
        let low = unsafe tree(&state, Layout.lowBits, bits: 4, memory, &log)
        return high &+ base &+ UInt32(truncatingIfNeeded: low)
    }

    /// A literal after `previous`, guided by `next` (a byte) or not (-1).
    @unsafe @inline(__always)
    static func literal(_ state: inout State, previous: UInt8, _ memory: Memory, _ log: inout some WeightLog) -> UInt8 {
        let context = Int(previous &>> 4) &* 256
        var value = 1
        var guide = state.next
        if guide >= 0 {
            let guided = Layout.guided &+ context &* 2
            while value < 0x100 {
                let expected = guide &>> 7 & 1
                let bit = unsafe bit(&state, guided &+ value &* 2 &+ expected, memory, &log)
                value = value &<< 1 | bit
                if bit != expected { break }
                guide &<<= 1
            }
        }
        let tree = Layout.literal &+ context
        while value < 0x100 {
            value = unsafe value &<< 1 | bit(&state, tree &+ value, memory, &log)
        }
        return UInt8(truncatingIfNeeded: value)
    }

    /// Decodes a literal or a match into the window: `true` at the end code. On trial, the window is written only
    /// once the step's codes were read within the staged input.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a distance past any the format codes (corrupt input).
    @unsafe @inline(always)
    static func step(_ state: inout State, _ memory: Memory, _ log: inout some WeightLog, trial: Bool = false) throws(BytesError) -> Bool {
        let window = unsafe memory.window
        let mask = unsafe memory.mask
        let position = state.position
        if unsafe bit(&state, Layout.flag &+ (position & 3), memory, &log) == 0 {
            // Unsafe: the window's previous byte. Safe: masked into the window.
            let previous = unsafe window[(position &- 1) & mask]
            let byte = unsafe literal(&state, previous: previous, memory, &log)
            if unsafe trial && state.input > memory.staged { return false }
            // Unsafe: the window's byte at the position. Safe: masked into the window.
            unsafe window[position & mask] = byte
            state.position &+= 1
            state.next = -1
            return false
        }
        var length: Int
        var distance: UInt32
        if unsafe bit(&state, Layout.matchFlag, memory, &log) == 0 {
            length = unsafe Self.length(&state, memory, &log) &+ 2
            if length == 0x111 { return true }
            distance = unsafe Self.distance(&state, length: length, memory, &log)
            guard distance <= largestDistance else { throw .invalidValue }
            state.distances = (distance, state.distances.0, state.distances.1, state.distances.2)
        } else if unsafe bit(&state, Layout.repeatFlag, memory, &log) == 0 {
            distance = state.distances.0
            if unsafe bit(&state, Layout.repeatFirst &+ (position & 3), memory, &log) == 0 {
                length = 1
            } else {
                length = unsafe Self.length(&state, memory, &log) &+ 2
            }
        } else {
            if unsafe bit(&state, Layout.repeatSecond, memory, &log) == 0 {
                distance = state.distances.1
                state.distances = (distance, state.distances.0, state.distances.2, state.distances.3)
            } else if unsafe bit(&state, Layout.repeatThird, memory, &log) == 0 {
                distance = state.distances.2
                state.distances = (distance, state.distances.0, state.distances.1, state.distances.3)
            } else {
                distance = state.distances.3
                state.distances = (distance, state.distances.0, state.distances.1, state.distances.2)
            }
            length = unsafe Self.length(&state, memory, &log) &+ 2
        }
        if unsafe trial && state.input > memory.staged { return false }
        // The source, and the byte after the match's source as the window held it before the copy (as a period of
        // the source when the match overlaps itself).
        let back = Int(distance) &+ 1
        let source = position &- back
        if unsafe source < 0 && memory.statedWindow != 0 {
            unsafe Self.copyBeforeStart(&state, memory, source: source, back: back, length: length)
            return false
        }
        // Unsafe: the window's bytes. Safe: every index is masked into the window.
        unsafe state.next = Int(window[(source &+ (length < back ? length : length % back)) & mask])
        for index in 0..<length {
            unsafe window[(position &+ index) & mask] = window[(source &+ index) & mask]
        }
        state.position &+= length
        return false
    }

    /// A match reaching before the stream's start in a window smaller than the stream's own: its bytes as the stream's
    /// window holds them (XADMaster's, the stated size): before the start, its slot in that window if the stream
    /// has written it yet, else 0. The window in use never wraps (it holds the stream's size and a match), so a position is its index.
    @unsafe
    @inline(never)
    static func copyBeforeStart(_ state: inout State, _ memory: Memory, source: Int, back: Int, length: Int) {
        let position = state.position
        let stated = unsafe memory.statedWindow
        let window = unsafe memory.window
        func byte(at index: Int, written: Int) -> UInt8 {
            if index >= 0 { return unsafe window[index] }
            // The stated window's slot (a power of two), which holds a byte only once the stream reaches it.
            let slot = index & (stated &- 1)
            // Unsafe: a byte written earlier. Safe: `slot` is below what's written, in the unwrapped window.
            return slot < written ? unsafe window[slot] : 0
        }
        state.next = Int(byte(at: source &+ (length < back ? length : length % back), written: position))
        for index in 0..<length {
            // Unsafe: a store. Safe: the window holds the stream's size and a match past it.
            unsafe window[position &+ index] = byte(at: source &+ index, written: position &+ index)
        }
        state.position &+= length
    }
}

extension StuffItDarkhorseDecoder: @unchecked Sendable {}

extension StuffItDarkhorseDecoder: ByteTransform {
    /// What decoding throws: a malformed or cut-short stream, or one needing a larger window than allowed.
    public typealias Failure = BytesError

    /// 1: the decoder stages its input itself (up to 64 KiB), so it never asks to be given more than it was.
    public static var maximumUnitByteCount: Int { 1 }

    /// Decodes as much of `input` as it can into `output`: ``decompress(_:into:)`` as a pipeline stage, `.finish`
    /// saying the stream ends with `input`.
    ///
    /// - Parameters:
    ///   - input: The stream's next bytes, starting with any not consumed last time.
    ///   - output: Where to append the decoded bytes.
    ///   - flush: `.finish` when `input` ends the stream: it then decodes to the end or throws.
    /// - Returns: What was consumed and produced, and why it returned: at `.finish`, ``TransformStatus/finished`` or
    ///   ``TransformStatus/needsOutput``, never ``TransformStatus/needsInput``.
    /// - Throws: As ``decompress(_:into:)``; ``BytesError/insufficientData`` at `.finish` for a stream cut short.
    @inlinable
    public mutating func transform(_ input: RawSpan, into output: inout OutputRawSpan, flush: TransformFlush) throws(BytesError) -> TransformProgress {
        guard flush == .finish else { return try decompress(input, into: &output) }
        return try finish(input, into: &output)
    }
}

extension StuffItDarkhorseDecoder: ResettableByteTransform {}
