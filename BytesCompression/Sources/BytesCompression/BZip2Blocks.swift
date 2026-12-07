package import Bytes

// bzip2 blocks found by their magic and decoded on their own: what decoding a stream's blocks in parallel needs
// (BytesCompressionAsync's `ParallelStreamSource`), as lbzip2 does. A block starts at any bit, with no index, so a
// scan finds every place its 48-bit magic appears; most are blocks, a few may be the same bits inside compressed
// data. The caller accepts a block only where the previous one's decoding ended exactly (or at its stream's start),
// so a false match is decoded at worst and never accepted.

/// Finds bzip2's 48-bit block magic (0x314159265359) at any bit.
package enum BZip2BlockScan {
    /// The magic placed at bit `shift` (0 through 7) of a 64-bit big-endian window, and the window bits it covers.
    @inline(__always)
    static func pattern(_ shift: Int) -> (value: UInt64, mask: UInt64) {
        let up = UInt64(truncatingIfNeeded: 16 &- shift)
        return (BZip2Stream.blockMagic &<< up, ((1 &<< 48) &- 1) &<< up)
    }

    /// The first bit at or after `fromBit` of `bytes` where all 48 bits of the block magic are, or `nil`.
    ///
    /// Bytes 1 and 2 of the 8 bytes from the magic's first byte are inside it whatever its shift, so 16 bytes at a time
    /// are tested for the 8 shifts' pairs (`cmeq`s), and each match is checked whole.
    package static func next(in bytes: RawSpan, fromBit: Int) -> Int? {
        let count = bytes.byteCount
        guard fromBit >= 0, fromBit &+ 48 <= count &<< 3 else { return nil }
        return bytes.withUnsafeBytes { buffer in
            // Unsafe: loads from the buffer. Safe: every load is within `count` bytes (each says how).
            let base = buffer.baseAddress!
            var byte = fromBit &>> 3
            if let found = unsafe check(base, count: count, byte: byte, fromShift: fromBit & 7) { return found }
            byte &+= 1
            // Splats of each shift's bytes 1 and 2, in registers for the loop.
            let (a0, b0) = splats(0), (a1, b1) = splats(1), (a2, b2) = splats(2), (a3, b3) = splats(3)
            let (a4, b4) = splats(4), (a5, b5) = splats(5), (a6, b6) = splats(6), (a7, b7) = splats(7)
            // Lane i of a block is the magic starting at byte `byte + i`: its bytes 1 and 2 are at `byte + i + 1` and
            // `+ 2`, and the whole check reads 8 bytes from `byte + i`, so 16 lanes need 24 bytes.
            while count &- byte >= 24 {
                let ones = unsafe (base + (byte &+ 1)).loadUnaligned(as: SIMD16<UInt8>.self)
                let twos = unsafe (base + (byte &+ 2)).loadUnaligned(as: SIMD16<UInt8>.self)
                let low = ((ones .== a0) .& (twos .== b0)) .| ((ones .== a1) .& (twos .== b1)) .| ((ones .== a2) .& (twos .== b2))
                    .| ((ones .== a3) .& (twos .== b3))
                let high = ((ones .== a4) .& (twos .== b4)) .| ((ones .== a5) .& (twos .== b5)) .| ((ones .== a6) .& (twos .== b6))
                    .| ((ones .== a7) .& (twos .== b7))
                let matches = ByteMatches(low .| high)
                if matches.any {
                    // A nibble per lane.
                    var lanes = matches.nibbleMask
                    while lanes != 0 {
                        let lane = lanes.trailingZeroBitCount &>> 2
                        if let found = unsafe check(base, count: count, byte: byte &+ lane, fromShift: 0) { return found }
                        lanes &= ~(UInt64(0xF) &<< UInt64(lane &<< 2))
                    }
                }
                byte &+= 16
            }
            while byte &<< 3 &+ 48 <= count &<< 3 {
                if let found = unsafe check(base, count: count, byte: byte, fromShift: 0) { return found }
                byte &+= 1
            }
            return nil
        }
    }

    /// Splats of bytes 1 and 2 of the magic at bit `shift` of a window.
    @inline(__always)
    static func splats(_ shift: Int) -> (SIMD16<UInt8>, SIMD16<UInt8>) {
        let value = pattern(shift).value
        return (SIMD16(repeating: UInt8(truncatingIfNeeded: value &>> 48)), SIMD16(repeating: UInt8(truncatingIfNeeded: value &>> 40)))
    }

    /// The magic at a bit of byte `byte` of the `count` bytes at `base`, at or after bit `fromShift` of it, if it's
    /// there whole. Out of line: the scan's loop calls it only where bytes 1 and 2 match.
    ///
    /// Unsafe: `base` must hold `count` bytes, and `byte` be below `count`.
    @unsafe @inline(never)
    static func check(_ base: UnsafeRawPointer, count: Int, byte: Int, fromShift: Int) -> Int? {
        // 8 bytes from `byte`, zeros past the end (a match must still end by the end: checked below).
        var window: UInt64 = 0
        if count &- byte >= 8 {
            // Unsafe: 8 bytes, which remain from `byte`.
            window = UInt64(bigEndian: unsafe base.loadUnaligned(fromByteOffset: byte, as: UInt64.self))
        } else {
            for index in 0..<(count &- byte) {
                // Unsafe: a byte below `count`.
                window |= UInt64(unsafe base.load(fromByteOffset: byte &+ index, as: UInt8.self)) &<< UInt64(56 &- 8 &* index)
            }
        }
        for shift in fromShift..<8 {
            let (value, mask) = pattern(shift)
            if window & mask == value, byte &<< 3 &+ shift &+ 48 <= count &<< 3 { return byte &<< 3 &+ shift }
        }
        return nil
    }
}

/// One bzip2 block decoded on its own, from its magic at any bit: for decoding a stream's blocks in parallel. Its
/// workspace is ``BZip2Decoder``'s (7.8 MB, made once).
///
/// ```swift
/// var decoder = BZip2BlockDecoder()
/// let block = try decoder.decodeBlock(compressed, atBit: bit)        // into the workspace: its end, length, CRC
/// let count = try decoder.expand(block, into: output)                // the run-length coding undone, CRC checked
/// ```
@safe
package struct BZip2BlockDecoder: ~Copyable {
    var workspace = BZip2Workspace()

    /// The most a bzip2 block's compressed bytes take: up to 18,002 selectors of 50 symbols of up to 20 bits, and its
    /// tables (about 2.26 MB in all). Past this from a block's start, its end has been passed.
    package static var maximumCompressedSize: Int { 2_400_000 }

    /// The most a block of `length` bytes (before its run-length coding is undone) can decode to: every 5 bytes 4
    /// equal ones and a count of 255 more.
    package static func maximumExpandedSize(_ length: Int) -> Int { (length / 5 + 1) &* 259 }

    /// A block decoded into the workspace.
    package struct Block: Sendable {
        /// The bit after the block's last symbol, from the start of the input it was decoded from.
        package var endBit: Int
        /// Its bytes before the run-length coding is undone (what a stream's level limits).
        package var length: Int
        /// The CRC its header stores (of its decoded bytes).
        package var storedCRC: UInt32
    }

    package init() {}

    /// Decodes the block whose magic is at bit `bit` of `input`: its header, tables, and symbols, and the inverse
    /// Burrows–Wheeler transform, into the workspace (``expand(_:into:)`` writes its bytes out).
    ///
    /// - Parameter limit: The most bytes the block may hold before its run-length coding is undone: its stream's
    ///   level times 100,000 (900,000 when not yet known: the caller checks ``Block/length`` against the stream's).
    /// - Throws: ``BytesError/insufficientData`` if the input ends inside the block; ``BytesError/invalidValue`` for
    ///   no magic at `bit` or corrupt data.
    package mutating func decodeBlock(_ input: RawSpan, atBit bit: Int, limit: Int = 900_000) throws(BytesError) -> Block {
        guard bit >= 0, bit &+ 48 <= input.byteCount &<< 3 else { throw .insufficientData }
        // Unsafe: the workspace's address. Safe: the workspace lives as long as the decoder, which this call borrows.
        let workspace = unsafe workspace.base
        return try input.withUnsafeBytes { buffer throws(BytesError) -> Block in
            // Unsafe: the input's address and the workspace's regions, as `BZip2Stream.decodeStream` uses them. Safe:
            // the bit reader checks every load against `count` (zeros past it); the regions are the workspace's.
            let base = buffer.baseAddress!
            var bits = unsafe BZip2Bits(base, end: buffer.count, at: bit &>> 3)
            bits.skip(bit & 7)
            guard bits.read(48) == BZip2Stream.blockMagic else { throw bits.valueError }
            let storedCRC = UInt32(truncatingIfNeeded: bits.read(32))
            let randomized = bits.read(1) != 0
            let origin = Int(truncatingIfNeeded: bits.read(24))
            var tables = try unsafe BZip2Stream.readTableHeader(&bits, workspace: workspace)
            let complete: Bool
            (bits, complete) = try unsafe BZip2Stream.readTableBody(bits, &tables, workspace: workspace)
            guard complete else { throw .insufficientData }
            let length: Int
            let runCount: Int
            (bits, length, runCount) = try unsafe BZip2Stream.decodeSymbols(bits, header: tables.header, workspace: workspace, blockLimit: limit)
            guard !bits.isOverrun else { throw .insufficientData }
            guard origin < length else { throw .invalidValue }
            if length >= BZip2Segments.minimumBlock {
                unsafe BZip2Stream.linkPadded(workspace, count: runCount)
                try unsafe BZip2Segments.walk(workspace, count: length, origin: origin)
            } else {
                unsafe BZip2Stream.link(workspace, count: runCount)
                unsafe BZip2Stream.walk(workspace, count: length, origin: origin)
            }
            let block = unsafe (workspace + BZip2Workspace.runs).assumingMemoryBound(to: UInt8.self)
            if randomized { unsafe BZip2Stream.derandomize(block, count: length) }
            return Block(endBit: bits.bitPosition, length: length, storedCRC: storedCRC)
        }
    }

    /// Undoes the run-length coding of `block` (the last ``decodeBlock(_:atBit:limit:)`` decoded) into `output`, and
    /// checks its CRC. Can be called again with a larger output.
    ///
    /// - Returns: The bytes written.
    /// - Throws: ``BytesError/insufficientCapacity`` if they don't fit (``maximumExpandedSize(_:)`` always does);
    ///   ``BytesError/checksumMismatch`` for a CRC that doesn't match; ``BytesError/invalidValue`` for a run with no
    ///   count.
    @unsafe
    package func expand(_ block: Block, into output: UnsafeMutableRawBufferPointer) throws(BytesError) -> Int {
        // Unsafe: the workspace's block bytes (written by `decodeBlock`) and the output (the caller's, valid for the
        // call; a placeholder for an empty one, never written: every write is checked against its count).
        let bytes = unsafe UnsafePointer((workspace.base + BZip2Workspace.runs).assumingMemoryBound(to: UInt8.self))
        let base = unsafe (output.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self)
        let produced = try unsafe BZip2Stream.expandRuns(bytes, count: block.length, output: base, at: 0, capacity: output.count, overrun: .insufficientCapacity)
        guard unsafe BZip2CRC.checksum(base, count: produced) == block.storedCRC else { throw .checksumMismatch }
        return produced
    }

    /// Checks `block`'s CRC (the last ``decodeBlock(_:atBit:limit:)`` decoded) by undoing its run-length coding into
    /// `scratch` a piece at a time, so its bytes can be expanded elsewhere, unchecked, knowing they're right.
    ///
    /// Unsafe: `scratch` must be writable during the call (any size from 16 bytes).
    ///
    /// - Throws: ``BytesError/checksumMismatch`` for a CRC that doesn't match; ``BytesError/invalidValue`` for a run
    ///   with no count.
    @unsafe
    package func verify(_ block: Block, scratch: UnsafeMutableRawBufferPointer) throws(BytesError) {
        var expander = BZip2RunExpander()
        // Unsafe: the workspace's block bytes, `length` of them (written by `decodeBlock`).
        let bytes = unsafe UnsafeRawPointer(workspace.base + BZip2Workspace.runs)
        while !expander.isDone(block.length) {
            _ = try unsafe expander.expand(bytes, length: block.length, into: scratch)
        }
        guard expander.crc == block.storedCRC else { throw .checksumMismatch }
    }

    /// Copies `block`'s bytes (the last ``decodeBlock(_:atBit:limit:)`` decoded; its run-length coding not undone) to
    /// `destination`, for a ``BZip2RunExpander`` to expand elsewhere.
    ///
    /// Unsafe: `destination` must have room for `block.length` bytes.
    @unsafe
    package func copyBlock(_ block: Block, to destination: UnsafeMutableRawPointer) {
        // Unsafe: the workspace's block bytes, `length` of them (written by `decodeBlock`), and the caller's room.
        unsafe destination.copyMemory(from: workspace.base + BZip2Workspace.runs, byteCount: block.length)
    }

    /// The 32 bits at bit `bit` of `input` (zeros past its end), for a stream's end marker's CRC and what follows a
    /// block.
    package static func bits(_ input: RawSpan, at bit: Int, count: Int) -> UInt64 {
        precondition(count >= 1 && count <= 56 && bit >= 0, "1 to 56 bits")
        return input.withUnsafeBytes { buffer in
            // Unsafe: the input's address. Safe: the bit reader checks every load against the count (zeros past it).
            var bits = unsafe BZip2Bits(buffer.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, end: buffer.count, at: min(bit &>> 3, buffer.count))
            if bit &>> 3 < buffer.count { bits.skip(bit & 7) }
            return bits.read(count)
        }
    }
}

// It owns its memory (no references are shared), and being `~Copyable`, only one owner can use it.
extension BZip2BlockDecoder: @unchecked Sendable {}

/// Undoes a block's run-length coding (bzip2's first stage: 4 equal bytes, then a count of more) into outputs of any
/// size, a piece at a time, and computes its CRC: a block's bytes expand up to 52 times, so a parallel decoder keeps
/// them as they are (at most 900,000) and expands them where they're written.
///
/// ```swift
/// var expander = BZip2RunExpander()
/// while !expander.isDone(length) { let written = try expander.expand(bytes, length: length, into: room) }
/// guard expander.crc == block.storedCRC else { … }
/// ```
package struct BZip2RunExpander: Sendable {
    var state = BZip2Expansion()
    var running: UInt32 = 0xFFFF_FFFF

    package init() {}

    /// Whether all of a block of `length` bytes is expanded.
    package func isDone(_ length: Int) -> Bool { state.isDone(count: length) }

    /// The CRC of what was written so far.
    package var crc: UInt32 { ~running }

    /// Expands more of the block's `length` bytes at `block` into `output`, stopping where it fills.
    ///
    /// Unsafe: `block` must hold `length` bytes, and `output` be writable, during the call.
    ///
    /// - Returns: The bytes written.
    /// - Throws: ``BytesError/invalidValue`` for a block ending in 4 equal bytes with no count.
    /// - Parameter checksum: Whether to compute the CRC (``crc``): not for bytes already verified
    ///   (``BZip2BlockDecoder/verify(_:scratch:)``).
    @unsafe
    package mutating func expand(
        _ block: UnsafeRawPointer, length: Int, into output: UnsafeMutableRawBufferPointer, checksum: Bool = true
    ) throws(BytesError) -> Int {
        guard let base = output.baseAddress else { return 0 }
        // Unsafe: as `BZip2Stream.expand` says, over the caller's block and output.
        let (next, end) = try unsafe BZip2Stream.expandRunsResumably(
            block.assumingMemoryBound(to: UInt8.self), count: length, from: state, output: base.assumingMemoryBound(to: UInt8.self), at: 0,
            capacity: output.count
        )
        state = next
        if checksum { running = unsafe BZip2CRC.extend(running, base.assumingMemoryBound(to: UInt8.self), count: end) }
        return end
    }
}
