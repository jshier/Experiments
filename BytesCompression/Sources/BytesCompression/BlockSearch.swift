//
//  BlockSearch.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

/// Finds where a dynamic block may begin in the middle of a DEFLATE stream, at any bit.
///
/// Three things are looked at that random bits seldom have together: the type (not the last block, dynamic), at most 286 literals' and 30
/// distances' codes, and a code for the code lengths that's complete, as zlib demands. The first two for 48 positions at once, with a word's
/// bits as the lanes. What passes is a guess all the same: `MessageTables.read` tells more, and that a block before ends there everything.
package enum BlockSearch {
    /// Bytes after a position without which it isn't looked at.
    static var margin: Int { 16 }

    /// For four code lengths of 3 bits, the share of all codes of 7 bits that they take.
    package static let shares: [UInt16] = (0..<4096).map { lengths in
        (0..<4).reduce(0) { sum, index in
            let length = lengths >> (index * 3) & 7
            return sum + (length == 0 ? 0 : 128 >> length)
        }
    }

    /// The first position from `start` at which a block may begin.
    ///
    /// - Parameters:
    ///   - input: The compressed bytes.
    ///   - start: The bit to begin at.
    ///   - end: The bit before which it has to be.
    ///   - shares: ``shares``.
    /// - Returns: The position of the block's first bit, or `nil`.
    @inline(never)
    package static func candidate(in input: RawSpan, from start: Int, to end: Int, _ shares: Span<UInt16>) -> Int? {
        precondition(start >= 0 && shares.count == 4096)
        let end = min(end, (input.byteCount &- margin) &* 8)
        var byte = start &>> 3
        var isAllowed: UInt64 = (1 &<< 48 &- 1) & (~0 &<< UInt64(truncatingIfNeeded: start & 7))
        while byte &* 8 < end {
            // Unsafe: an unchecked load. Safe: `margin` bytes follow every position before `end`.
            let word = UInt64(littleEndian: unsafe input.unsafeLoadUnaligned(fromUncheckedByteOffset: byte, as: UInt64.self))
            // Bit n of each says something of a block that begins at bit n: its first bits are 0, 0, 1; then 5 bits each for the counts, of
            // which 30 and 31 don't exist: their upper four bits are ones.
            let isDynamic = ~word & ~(word &>> 1) & (word &>> 2)
            let pairs = word & (word &>> 1)
            let fours = pairs & (pairs &>> 2)
            var candidates = isDynamic & ~(fours &>> 4) & ~(fours &>> 9) & isAllowed
            while candidates != 0 {
                let bit = candidates.trailingZeroBitCount
                candidates &= candidates &- 1
                let count = Int(truncatingIfNeeded: word &>> UInt64(truncatingIfNeeded: bit &+ 13)) & 15 &+ 4
                let first = byte &* 8 &+ bit &+ 17
                // Unsafe and safe as above: at most 8 bytes after `byte`. All 57 bits are in it, after 7 at most.
                let lengths = UInt64(littleEndian: unsafe input.unsafeLoadUnaligned(fromUncheckedByteOffset: first &>> 3, as: UInt64.self))
                    &>> UInt64(truncatingIfNeeded: first & 7) & (1 &<< UInt64(truncatingIfNeeded: count &* 3) &- 1)
                var sum: UInt16 = 0
                for index in 0..<5 {
                    // Unsafe: an unchecked element. Safe: the index has 12 bits, and there are 4,096 (checked above).
                    sum &+= unsafe shares[unchecked: Int(truncatingIfNeeded: lengths &>> UInt64(truncatingIfNeeded: index &* 12)) & 4095]
                }
                if sum == 128 {
                    let position = byte &* 8 &+ bit
                    return position < end ? position : nil
                }
            }
            isAllowed = 1 &<< 48 &- 1
            byte &+= 6
        }
        return nil
    }
}
