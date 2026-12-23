internal import Bytes

// Compact Pro's run coding, the last thing done to every fork: `81 82 N` repeats the byte before it N - 1 times, `81 82 00` is the
// two bytes 81 82, and an 81 followed by anything else is itself, what follows it read afresh. Written from The Unarchiver's
// wiki ("Rle8182Algorithm").

/// The expansion of Compact Pro's runs, a piece at a time: an escape or a run may be cut anywhere, by the end of the input or of
/// the output's room.
struct EscapedRuns {
    /// The bytes of an escape read so far: 0, 1 (81), or 2 (81 82).
    private var escape = 0
    /// The last byte written, which a run repeats; 0 before the first.
    private var previous: UInt8 = 0
    /// Copies of ``previous`` still to write.
    private var pending = 0
    /// After those, an 82: the second byte of an escaped 81 82.
    private var owesSecond = false

    /// Whether a run, or an escaped 81 82, goes on past what was written.
    var hasPending: Bool { pending > 0 || owesSecond }

    /// Appends as much of `input`'s expansion as fits in `limit` bytes.
    ///
    /// - Parameter limit: At most the output's free capacity.
    /// - Returns: The bytes read: all of the input, unless the output's `limit` stopped it.
    @inline(never)
    mutating func expand(_ input: RawSpan, into output: inout OutputRawSpan, limit: Int) -> Int {
        // In locals: `self` stays in memory through an out-of-line call.
        var state = self
        defer { self = state }
        let end = output.byteCount &+ limit
        var read = 0
        while true {
            if state.pending > 0 {
                let count = min(state.pending, end &- output.byteCount)
                output.append(repeating: state.previous, count: count, as: UInt8.self)
                state.pending &-= count
                guard state.pending == 0 else { return read }
            }
            if state.owesSecond {
                state.owesSecond = false
                state.previous = 0x82
                state.pending = 1
                continue
            }
            guard read < input.byteCount, output.byteCount < end else { return read }
            if state.escape == 0 {
                let rest = input.extracting(read..<min(input.byteCount, read &+ (end &- output.byteCount)))
                let count = output.append(copying: rest, upTo: 0x81)
                read &+= count
                if count > 0 { state.previous = rest.byte(at: count &- 1) }
                guard count < rest.byteCount else { continue }
                read &+= 1
                state.escape = 1
                guard read < input.byteCount else { return read }
            }
            let byte = input.byte(at: read)
            if state.escape == 1 {
                guard byte == 0x82 else {
                    state.endEscape()
                    continue
                }
                state.escape = 2
                read &+= 1
                continue
            }
            read &+= 1
            state.escape = 0
            if byte == 0 {
                state.previous = 0x81
                state.pending = 1
                state.owesSecond = true
            } else {
                state.pending = Int(byte) &- 1
            }
        }
    }

    /// The input ended: an 81 it ended with is itself.
    mutating func finish() {
        if escape == 1 { endEscape() }
    }

    private mutating func endEscape() {
        escape = 0
        previous = 0x81
        pending = 1
    }
}
