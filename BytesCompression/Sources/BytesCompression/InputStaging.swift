internal import Bytes

/// How decoders whose steps can't stop in the middle of their input stage it: in an area of their own memory, where what's staged is contiguous whatever pieces it came
/// in, with zeros after it for a reader that loads past the end. The area and the count of staged bytes are the decoder's (its loops read both); this is the one way more
/// input gets there.
enum InputStaging {
    /// Moves what's unread to the area's start once half is read, or when it's full, then stages as much of `input` as fits, and zeros the slack if the data's end moved: with
    /// no new input too, or a reader past the end would find the bytes that were moved. (Or else it's as the last call left it.)
    ///
    /// - Parameters:
    ///   - input: The stream's next bytes.
    ///   - position: The next byte to read. (Past `count` for a reader in the slack: it stays as far past it.)
    ///   - base: The area, `capacity` bytes and `slack` more.
    ///   - count: The bytes staged.
    ///   - slack: How many zeros follow the staged bytes; 0 for a reader that never loads past them.
    ///   - movesWhenFull: Whether a full area makes room with less than half read. Not where this runs on every pass of a decoding loop: each would move it all.
    /// - Returns: The bytes of `input` staged, and how far the unread ones moved: the caller takes `moved` from each position it keeps in the area.
    /// - Safety: `base` has room for `capacity + slack` bytes, `count` of them initialized and no more than `capacity`; `position` isn't negative.
    @unsafe @inline(__always)
    static func stage(
        _ input: RawSpan, position: Int, in base: UnsafeMutableRawPointer, count: inout Int, capacity: Int, slack: Int, movesWhenFull: Bool = true
    ) -> (taken: Int, moved: Int) {
        var moved = 0
        if position >= capacity / 2 || (movesWhenFull && input.byteCount > 0 && position > 0 && count == capacity) {
            moved = min(position, count)
            // Unsafe: a move within the area. Safe: `moved..<count` is staged (or nothing is left).
            unsafe base.copyMemory(from: base + moved, byteCount: count &- moved)
            count &-= moved
        }
        let taken = min(input.byteCount, capacity &- count)
        if taken > 0 {
            input.withUnsafeBytes { bytes in
                // Unsafe: a copy into the area. Safe: `taken` bytes (so a base address) fit before its capacity.
                unsafe (base + count).copyMemory(from: bytes.baseAddress!, byteCount: taken)
            }
            count &+= taken
        }
        if slack > 0, moved > 0 || taken > 0 {
            // Unsafe: zeros after the data. Safe: `count` is at most the capacity, and the slack follows it.
            unsafe (base + count).initializeMemory(as: UInt8.self, repeating: 0, count: slack)
        }
        return (taken, moved)
    }
}
