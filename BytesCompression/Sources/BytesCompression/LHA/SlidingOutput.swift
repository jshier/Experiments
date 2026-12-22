internal import Bytes

/// Where a decoder with a small history is in its window and its stream: a linear buffer that decoding runs ahead in,
/// delivered to the caller's output, whose last `history` bytes slide back to its start when the next match may not fit.
/// `LZHUFDecoder`'s and `LArcDecoder`'s; the window's memory is theirs.
struct SlidingOutput {
    /// The most a match reaches back.
    let history: Int
    /// The last place a symbol may start in the window: its size less the longest match and the copy's overrun.
    let room: Int
    var decodedSize = 0
    /// The stream position of the window's start (negative while the initial history is in it).
    var base: Int
    /// Where the next byte is decoded to in the window, and where delivery continues from.
    var cursor: Int
    var delivered: Int

    init(history: Int, windowCapacity: Int, longestMatch: Int) {
        self.history = history
        room = windowCapacity &- longestMatch &- LZCopy.overrun
        base = -history
        cursor = history
        delivered = history
    }

    /// Starts a stream: the window's first `history` bytes are what the format has before it.
    mutating func reset() {
        base = -history
        cursor = history
        delivered = history
    }

    /// Where the decoded bytes the caller gets end in the window: at the cursor, or the stated size.
    /// (`base + cursor` is a stream position, at least 0, so neither difference overflows.)
    @inline(__always) var deliverable: Int { cursor &- max(0, (base &+ cursor) &- decodedSize) }

    /// The stated size is decoded.
    @inline(__always) var isComplete: Bool { base &+ cursor >= decodedSize }

    /// Hands decoded bytes to `output`: `false` if some are left (it's full).
    @unsafe @inline(__always)
    mutating func deliver(_ window: UnsafeMutableRawPointer, into output: inout OutputRawSpan) -> Bool {
        if delivered < deliverable {
            let count = min(deliverable &- delivered, output.freeCapacity)
            // Unsafe: a view of the window's bytes. Safe: `delivered + count` is at most the cursor, within it.
            output.append(copying: unsafe RawSpan(_unsafeStart: window + delivered, byteCount: count))
            delivered &+= count
        }
        return delivered >= deliverable
    }

    /// With everything delivered: slides the history to the window's start if the next symbol may not fit, and gives where
    /// decoding stops, just past `room` or at the stated size (as a window index, from stream positions: `decodedSize -
    /// base` overflows near `Int.max`).
    @unsafe @inline(__always)
    mutating func nextLimit(_ window: UnsafeMutableRawPointer) -> Int {
        if cursor > room {
            // Unsafe: a move within the window. Safe: `cursor - history ..< cursor` is within it.
            unsafe window.copyMemory(from: window + (cursor &- history), byteCount: history)
            base &+= cursor &- history
            cursor = history
            delivered = history
        }
        return cursor &+ min(room &+ 1 &- cursor, decodedSize &- (base &+ cursor))
    }
}
