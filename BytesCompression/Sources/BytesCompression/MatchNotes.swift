//
//  MatchNotes.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes

/// The matches of a piece of a DEFLATE stream that was decoded without the 32 KB before it, in order: where, how long, from how far back.
///
/// The piece was decoded with other bytes there. Its literals are right, and its matches as far as what they copied is. So once the true
/// 32 KB are in place, copying all matches again in the same order makes every byte right: at each, everything before it is.
///
/// Unsafe to make: it writes and reads through an address, as the loop that decodes has it in a register. Whoever made it has to keep the memory.
@safe
package struct MatchNotes {
    private let base: UnsafeMutablePointer<UInt64>
    private let capacity: Int
    private(set) var count = 0

    /// - Parameter base: Room for `capacity` notes, for as long as the value is used.
    @unsafe
    package init(base: UnsafeMutablePointer<UInt64>, capacity: Int) {
        unsafe self.base = base
        self.capacity = capacity
    }

    /// Without any room: for the loops that take none.
    static var none: Self {
        // Unsafe: an address of nothing. Safe: without capacity nothing is read or written there.
        @inline(__always) get { unsafe Self(base: UnsafeMutablePointer(bitPattern: 8).unsafelyUnwrapped, capacity: 0) }
    }

    package var room: Int { @inline(__always) get { capacity &- count } }

    /// Notes a match.
    ///
    /// Unsafe: unchecked. There has to be room.
    @unsafe @inline(__always)
    package mutating func append(at offset: Int, length: Int, distance: Int) {
        // Unsafe and safe as said above. 32,768, the largest distance, fits, and so do offsets: pieces have a few MB.
        unsafe base[count] = UInt64(truncatingIfNeeded: offset | length &<< 32 | distance &<< 48)
        count &+= 1
    }

    /// Copies all matches again, in order.
    ///
    /// The ends are exact: what's after a match is a literal, right already, or the next match's.
    ///
    /// - Parameters:
    ///   - output: What was decoded into: as much as then, from the same place, with the true bytes before the piece; and after its end 16 bytes or more.
    ///   - patterns: ``patterns``.
    @inline(never)
    package func replay(in output: inout MutableRawSpan, _ patterns: Span<SIMD16<UInt8>>) {
        precondition(patterns.count == 33 && output.byteCount >= 32)
        let last = output.byteCount &- 16
        for index in 0..<count {
            // Unsafe (all of it): unchecked loads and stores. Safe: the decoder checked every match when it copied it, against the same start, and
            // its end against the end of the room, 16 bytes or more before that of `output` (checked here again: a register that begins at
            // or before the match's end is in it). A distance below 16 looks 16 bytes back: checked, too.
            let note = unsafe base[index]
            var offset = Int(truncatingIfNeeded: note & 0xFFFF_FFFF)
            var left = Int(truncatingIfNeeded: note &>> 32 & 0xFFFF)
            let distance = Int(truncatingIfNeeded: note &>> 48)
            precondition(offset &+ left <= last)
            if distance >= 16 {
                while left > 16 {
                    unsafe Self.store(Self.load(output, at: offset &- distance), &output, at: offset)
                    offset &+= 16
                    left &-= 16
                }
                let new = unsafe Self.load(output, at: offset &- distance)
                unsafe Self.store(new, &output, at: offset, count: left, patterns)
            } else {
                // The last bytes repeated: one register that has them from the first on, stored at multiples of the distance.
                precondition(offset >= 16)
                let new = unsafe ByteLanes(patterns[unchecked: distance]).lookup(in: Self.load(output, at: offset &- 16))
                let step = 16 &- 16 % distance
                while left > 16 {
                    unsafe Self.store(new, &output, at: offset)
                    offset &+= step
                    left &-= step
                }
                unsafe Self.store(new, &output, at: offset, count: left, patterns)
            }
        }
    }

    /// For distance n below 16, at n: of the 16 bytes before a match, those it repeats. For the first n bytes of a register, at 16 + n: ones there.
    package static let patterns: [SIMD16<UInt8>] = (0..<33).map { index in
        var lanes = SIMD16<UInt8>()
        for lane in 0..<16 {
            lanes[lane] = index >= 16 ? (lane < index - 16 ? 0xFF : 0) : index == 0 ? 0 : UInt8(16 - index + lane % index)
        }
        return lanes
    }

    @unsafe @inline(__always)
    private static func load(_ output: borrowing MutableRawSpan, at offset: Int) -> SIMD16<UInt8> {
        // Unsafe and safe as its caller's.
        unsafe output.bytes.unsafeLoadUnaligned(fromUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
    }

    @unsafe @inline(__always)
    private static func store(_ lanes: SIMD16<UInt8>, _ output: inout MutableRawSpan, at offset: Int) {
        // Unsafe and safe as its caller's.
        unsafe output.storeBytes(of: lanes, toUncheckedByteOffset: offset, as: SIMD16<UInt8>.self)
    }

    /// The first `count` lanes, at most 16; what's after them stays.
    @unsafe @inline(__always)
    private static func store(_ lanes: SIMD16<UInt8>, _ output: inout MutableRawSpan, at offset: Int, count: Int, _ patterns: Span<SIMD16<UInt8>>) {
        // Unsafe and safe as its caller's.
        let mask = unsafe patterns[unchecked: 16 &+ count]
        let old = unsafe load(output, at: offset)
        unsafe store((lanes & mask) | (old & ~mask), &output, at: offset)
    }
}
