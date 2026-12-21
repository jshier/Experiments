internal import Bytes

/// The inverse move-to-front transform over a list of 256 bytes, shared by bzip2, StuffIt X's Cyanide and Iron,
/// StuffIt's Arsenic, and Brotli's context maps.
///
/// The list's first 16 bytes live in a register (`front`), the rest in memory (`list + 16` onwards): moves within
/// the first 16 positions, the common case, are all in registers, and longer ones shift 16 bytes at a time.
package enum MoveToFront {
    /// Moves the byte at `index` (0 through 255) of the move-to-front list to its front: the list's first 16
    /// bytes in `front`, the rest in memory at `list + 16`.
    ///
    /// The list's memory from 16 through `max(index, 31)` must be initialized; its first 16 bytes are never read.
    ///
    /// Unsafe: unchecked loads and stores in `list`, which callers keep valid by passing an `index` below 256 into a list
    /// of 256 bytes.
    ///
    /// - Returns: The byte.
    @unsafe @inline(__always)
    static func move(_ front: inout SIMD16<UInt8>, _ list: UnsafeMutableRawPointer, index: Int) -> UInt8 {
        // Unsafe: loads and stores within the list. Safe: `index` is below 256, the list's size; 16-byte moves
        // start at 16 or more and end at `index`.
        let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
        if likely(index < 16) {
            // The byte picked with a `tbl` (every lane), then lanes 1 through `index` take the lane before them
            // and lane 0 the byte: an `ext` and a select. All in registers, about 6 cycles from one move to the
            // next.
            let picked = ByteLanes(SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index))).lookup(in: front)
            let shifted = SIMD16<UInt8>(
                picked[15], front[0], front[1], front[2], front[3], front[4], front[5], front[6],
                front[7], front[8], front[9], front[10], front[11], front[12], front[13], front[14]
            )
            front = front.replacing(with: shifted, where: lanes .<= SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index)))
            return picked[0]
        }
        let byte = unsafe list.load(fromByteOffset: index, as: UInt8.self)
        let last = front[15]
        let second = unsafe (list + 16).loadUnaligned(as: SIMD16<UInt8>.self)
        if index < 32 {
            // Positions 16 through `index` of the second block take the byte before them.
            let shifted = SIMD16<UInt8>(
                last, second[0], second[1], second[2], second[3], second[4], second[5], second[6],
                second[7], second[8], second[9], second[10], second[11], second[12], second[13], second[14]
            )
            let moved = lanes .<= SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index &- 16))
            unsafe (list + 16).storeBytes(of: second.replacing(with: shifted, where: moved), as: SIMD16<UInt8>.self)
        } else {
            // From the top down, 16 bytes at a time (each move reads below what the previous one wrote), then
            // positions 16 through 31, from the second block loaded before any store.
            var offset = index &- 16
            while offset >= 16 {
                unsafe (list + (offset &+ 1)).storeBytes(of: (list + offset).loadUnaligned(as: SIMD16<UInt8>.self), as: SIMD16<UInt8>.self)
                offset &-= 16
            }
            let shifted = SIMD16<UInt8>(
                last, second[0], second[1], second[2], second[3], second[4], second[5], second[6],
                second[7], second[8], second[9], second[10], second[11], second[12], second[13], second[14]
            )
            unsafe (list + 16).storeBytes(of: shifted, as: SIMD16<UInt8>.self)
        }
        let splat = SIMD16<UInt8>(repeating: byte)
        front = SIMD16<UInt8>(
            splat[15], front[0], front[1], front[2], front[3], front[4], front[5], front[6],
            front[7], front[8], front[9], front[10], front[11], front[12], front[13], front[14]
        )
        return byte
    }

    /// ``move(_:_:index:)`` in a fixed shape past the front: every 16-byte block of the list's first half (of all of
    /// it when `usedBytes` is over 128) is loaded, shifted, and stored with the positions up to `index` selected,
    /// whatever the index, so no branch depends on it. bzip2's variant (`BZip2SymbolState`): a block of binary data
    /// moves mostly past index 15 (59% of x-ray's symbols), where the 16-bytes-at-a-time loop's data-dependent exit
    /// mispredicted (34% of issued work discarded); this shape cost x-ray −23% cycles for +26% instructions
    /// (`RESULTS-bzip2.md`, 2026-12-20). The other callers keep ``move(_:_:index:)``: they initialize only as far
    /// as their highest index (Brotli's `inverse`), or have no bound of their alphabet at hand.
    ///
    /// Unsafe: unchecked loads and stores in `list`. The list's memory from 16 through 127 (through 255 when
    /// `usedBytes` is over 128) must be initialized, `usedBytes` at most 256, and `index` below `usedBytes`; its
    /// first 16 bytes are never read.
    ///
    /// - Returns: The byte.
    @unsafe @inline(__always)
    static func moveInFixedShape(_ front: inout SIMD16<UInt8>, _ list: UnsafeMutableRawPointer, index: Int, usedBytes: Int) -> UInt8 {
        // The front path and the push written out as in `move`: shared `@inline(__always)` helpers for them measured
        // the same instructions but dickens +20% cycles in this caller.
        let lanes = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
        if likely(index < 16) {
            // The byte picked with a `tbl` (every lane), then lanes 1 through `index` take the lane before them
            // and lane 0 the byte: an `ext` and a select. All in registers, about 6 cycles from one move to the
            // next.
            let picked = ByteLanes(SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index))).lookup(in: front)
            let shifted = SIMD16<UInt8>(
                picked[15], front[0], front[1], front[2], front[3], front[4], front[5], front[6],
                front[7], front[8], front[9], front[10], front[11], front[12], front[13], front[14]
            )
            front = front.replacing(with: shifted, where: lanes .<= SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index)))
            return picked[0]
        }
        // Unsafe: the byte's load, and `shiftBlocks`' loads and stores. Safe: `index` is below `usedBytes`, at most
        // 256; the blocks are list + 16 through list + 127, or through list + 255 when `usedBytes` is over 128.
        let byte = unsafe list.load(fromByteOffset: index, as: UInt8.self)
        let target = SIMD16<UInt8>(repeating: UInt8(truncatingIfNeeded: index))
        // Two shapes, one taken for a whole block of symbols (`usedBytes` doesn't change within one): 7 blocks or 15.
        if usedBytes <= 128 {
            unsafe shiftBlocks(front, list, target, blockCount: 8)
        } else {
            unsafe shiftBlocks(front, list, target, blockCount: 16)
        }
        let splat = SIMD16<UInt8>(repeating: byte)
        front = SIMD16<UInt8>(
            splat[15], front[0], front[1], front[2], front[3], front[4], front[5], front[6],
            front[7], front[8], front[9], front[10], front[11], front[12], front[13], front[14]
        )
        return byte
    }

    /// Positions 16 through `target` (the index, in every lane) of the list's first `blockCount` 16-byte blocks (the
    /// front, block 0, included; it isn't stored) take the byte before them: per block from 1, a load, an `ext` with
    /// the block below (the front for the first), and a select against the block's positions, then a store. Unrolled
    /// for a constant `blockCount`.
    ///
    /// Unsafe: loads and stores at `list + 16` up to `list + 16 × blockCount`, which the caller keeps within the
    /// list (`blockCount` at most 16) and initialized.
    @unsafe @inline(__always)
    static func shiftBlocks(_ front: SIMD16<UInt8>, _ list: UnsafeMutableRawPointer, _ target: SIMD16<UInt8>, blockCount: Int) {
        var previous = front
        var positions = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
        var block = 1
        while block < blockCount {
            positions &+= SIMD16<UInt8>(repeating: 16)
            // Each block is loaded before its own store and after the one below it is stored: the stores don't
            // overlap the loads still to come.
            // Unsafe: the block's address, load, and store. Safe: `block` is 1 through `blockCount − 1`, at most 15,
            // so the 16 bytes at `list + 16 × block` are within the list's 256, initialized as the caller promises.
            let address = unsafe list + (block &<< 4)
            let current = unsafe address.loadUnaligned(as: SIMD16<UInt8>.self)
            let shifted = SIMD16<UInt8>(
                previous[15], current[0], current[1], current[2], current[3], current[4], current[5], current[6],
                current[7], current[8], current[9], current[10], current[11], current[12], current[13], current[14]
            )
            unsafe address.storeBytes(of: current.replacing(with: shifted, where: positions .<= target), as: SIMD16<UInt8>.self)
            previous = current
            block &+= 1
        }
    }

    /// Undoes the transform on `values[0..<count]` in place, with the identity list: each value is a position in the
    /// list, replaced by the byte there, which then moves to the front (Brotli's context maps, RFC 7932, 7.3).
    ///
    /// The list is initialized only as far as the highest value reaches (at least 32 bytes, which `move` reads), in
    /// 16-byte stores: positions past it are never read, since a move at `index` reads and writes only positions up
    /// to `index`.
    package static func inverse(_ values: inout MutableSpan<UInt8>, count: Int) {
        precondition(count <= values.count)
        var highest: UInt8 = 0
        var index = 0
        while index < count {
            highest = max(highest, values[index])
            index &+= 1
        }
        let blocks = max(2, (Int(highest) &+ 16) &>> 4)
        withUnsafeTemporaryAllocation(byteCount: 256, alignment: 16) { buffer in
            // Unsafe: the list's memory, 256 bytes on the stack. Safe: `blocks` is at most 16, so the stores stay in
            // it; `move` reads only positions up to `max(index, 31)`, all initialized, since every value is at most
            // `highest`.
            let list = buffer.baseAddress!
            var block = SIMD16<UInt8>(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15)
            var stored = 0
            while stored < blocks {
                unsafe (list + (stored &<< 4)).storeBytes(of: block, as: SIMD16<UInt8>.self)
                block &+= SIMD16<UInt8>(repeating: 16)
                stored &+= 1
            }
            var front = unsafe list.loadUnaligned(as: SIMD16<UInt8>.self)
            var index = 0
            while index < count {
                values[index] = unsafe move(&front, list, index: Int(values[index]))
                index &+= 1
            }
        }
    }
}
