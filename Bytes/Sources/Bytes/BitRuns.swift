// Runs of bits followed across words: what a parser that works on masks (a bit a byte, `ByteBlock`) does instead of a loop over the bytes.

/// Marks moved to the next place, over any number of words, the lowest first.
///
/// ```swift
/// var afterDots = MarkShift()
/// let mustBeDigits = afterDots.next(dots) // The byte after each dot, also when the dot was the last of the block before.
/// ```
@frozen
public struct MarkShift: Sendable {
    /// The last word.
    @usableFromInline var marks: UInt64 = 0

    @inlinable @inline(__always)
    public init() {}

    /// The places after this word's marks and the last one's.
    @inlinable @inline(__always)
    public mutating func next(_ marks: UInt64) -> UInt64 {
        // (One `extr` on ARM64.)
        let result = marks &<< 1 | self.marks &>> 63
        self.marks = marks
        return result
    }

    /// Whether the last word's last place was marked.
    @inlinable @inline(__always)
    public var isPending: Bool { marks &>> 63 != 0 }
}

/// Marks moved over runs of bits to the first place after them, across any number of words, the lowest first: an addition, whose carry goes through a run (Cameron's
/// "scan through", of the Parabix parsers).
///
/// ```swift
/// var overDigits = RunScan()
/// let ends = overDigits.end(from: starts, over: digits) // Where the digits that begin at each start end.
/// ```
///
/// A mark that isn't on a run stays where it is. No two marks may be on the same run.
@frozen
public struct RunScan: Sendable {
    /// Bit 63: whether a mark is still on its run at the end of the last word.
    @usableFromInline var carry: UInt64 = 0

    @inlinable @inline(__always)
    public init() {}

    /// Where the marks of this word, and the one that was still moving, come out of `runs`.
    @inlinable @inline(__always)
    public mutating func end(from marks: UInt64, over runs: UInt64) -> UInt64 {
        let sum = marks &+ runs &+ carry &>> 63
        // Where the sum carried out of the last place, that place was on a run and is 0 now.
        carry = runs & ~sum
        return sum & ~runs
    }

    /// Whether a mark is still on its run at the end of the last word.
    @inlinable @inline(__always)
    public var isPending: Bool { carry &>> 63 != 0 }
}
