package import Bytes

// An LZ4 frame file's headers read without decoding, and runs of a frame's independent blocks decoded on their own:
// what decoding a `.lz4` file in parallel needs (BytesCompressionAsync's `ParallelStreamSource`, which walks the block
// headers and hands each run to a decoder). `LZ4FrameDecoder` decodes the same frames in order, through the same header
// parser.

/// An LZ4 frame's header: its magic and its descriptor (lz4's `doc/lz4_Frame_format.md`).
package struct LZ4FrameDescriptor: Sendable {
    /// The frame's magic (`04 22 4D 18`).
    package static var magic: UInt32 { LZ4FrameDecoder.magic }
    /// The legacy frame's magic (`02 21 4C 18`).
    package static var legacyMagic: UInt32 { LZ4FrameDecoder.legacyMagic }
    /// Skippable frames' magics, less their low 4 bits.
    package static var skippableMagic: UInt32 { LZ4FrameDecoder.skippableMagic }
    /// The most bytes a header takes: the magic, the flags, the block descriptor, the content size, the dictionary ID,
    /// and the checksum byte.
    package static var maximumSize: Int { 19 }

    /// The header's bytes, magic included.
    package var size: Int
    /// Blocks decode on their own (`-BI`, lz4's default), or reach back into the frame's earlier ones (`-BD`).
    package var independentBlocks: Bool
    /// Each block is followed by its XXH32.
    package var blockChecksums: Bool
    /// The frame ends with its content's XXH32.
    package var contentChecksum: Bool
    /// What the frame decodes to, if it says.
    package var contentSize: Int?
    /// The frame names a dictionary (``LZ4FrameDecoder`` refuses it).
    package var hasDictionary: Bool
    /// The largest block: 64 KiB, 256 KiB, 1 MiB, or 4 MiB.
    package var blockMaximum: Int

    /// The flags byte (FLG) and the block descriptor (BD).
    private enum Flags {
        static var version: BitField<Int> { BitField(bits: 6...7) }
        static var independentBlocks: BitFlag { BitFlag(bit: 5) }
        static var blockChecksums: BitFlag { BitFlag(bit: 4) }
        static var hasContentSize: BitFlag { BitFlag(bit: 3) }
        static var contentChecksum: BitFlag { BitFlag(bit: 2) }
        static var reserved: BitFlag { BitFlag(bit: 1) }
        static var hasDictionaryID: BitFlag { BitFlag(bit: 0) }
        static var reservedHigh: BitFlag { BitFlag(bit: 7) }
        /// The largest block's size code: 4 through 7 (64 KiB to 4 MiB).
        static var sizeCode: BitField<Int> { BitField(bits: 4...6) }
        static var reservedLow: BitField<Int> { BitField(bits: 0...3) }
    }

    /// The header's size, magic included, from its flags byte (the byte after the magic).
    package static func size(flags: UInt8) -> Int {
        7 &+ (flags[Flags.hasContentSize] ? 8 : 0) &+ (flags[Flags.hasDictionaryID] ? 4 : 0)
    }

    /// The header's size with the content's size and no dictionary, as ``write(contentSize:sizeCode:to:)`` writes it.
    static var sizeWithContentSize: Int { 15 }

    /// The code of the smallest block size that holds `count` bytes, or of the largest, 4 MiB.
    static func sizeCode(forByteCount count: Int) -> Int {
        count <= 64 &<< 10 ? 4 : count <= 256 &<< 10 ? 5 : count <= 1 &<< 20 ? 6 : 7
    }

    /// Writes a frame's header, magic included: independent blocks, the content's size, and a checksum of the content at the end, as the `lz4` tool's with
    /// `-BI --content-size`.
    static func write(contentSize: Int, sizeCode: Int, to output: UnsafeMutableRawPointer) {
        var flags: UInt8 = 0
        flags[Flags.version] = 1
        flags[Flags.independentBlocks] = true
        flags[Flags.hasContentSize] = true
        flags[Flags.contentChecksum] = true
        var blockDescriptor: UInt8 = 0
        blockDescriptor[Flags.sizeCode] = sizeCode
        // Unsafe: stores, and a span over the descriptor just written. Safe: the caller has room for `sizeWithContentSize` bytes.
        unsafe output.storeBytes(of: magic.littleEndian, as: UInt32.self)
        unsafe output.storeBytes(of: flags, toByteOffset: 4, as: UInt8.self)
        unsafe output.storeBytes(of: blockDescriptor, toByteOffset: 5, as: UInt8.self)
        unsafe output.storeBytes(of: UInt64(contentSize).littleEndian, toByteOffset: 6, as: UInt64.self)
        let descriptor = unsafe RawSpan(_unsafeStart: output + 4, byteCount: 10)
        unsafe output.storeBytes(of: UInt8(truncatingIfNeeded: XXHash32.hash(descriptor) &>> 8), toByteOffset: 14, as: UInt8.self)
    }

    /// Parses the frame header at `bytes`' start (its magic is the frame's; not checked here).
    ///
    /// - Throws: ``BytesError/insufficientData`` if `bytes` ends inside the header; ``BytesError/checksumMismatch`` if
    ///   its checksum byte doesn't match (checked first: damage reads as damage, not as a reserved bit);
    ///   ``BytesError/unsupported`` for a version, reserved bit, or block size the format doesn't define.
    package init(parsing bytes: RawSpan) throws(BytesError) {
        guard bytes.byteCount >= 7 else { throw .insufficientData }
        let flags = bytes.byte(at: 4)
        let blockDescriptor = bytes.byte(at: 5)
        let size = Self.size(flags: flags)
        guard bytes.byteCount >= size else { throw .insufficientData }
        let checksum = bytes.byte(at: size &- 1)
        guard UInt8(truncatingIfNeeded: XXHash32.hash(bytes.extracting(4..<(size &- 1))) &>> 8) == checksum else { throw .checksumMismatch }
        let sizeCode = blockDescriptor[Flags.sizeCode]
        guard flags[Flags.version] == 1, !flags[Flags.reserved], !blockDescriptor[Flags.reservedHigh], blockDescriptor[Flags.reservedLow] == 0,
              sizeCode >= 4 else { throw .unsupported }
        self.size = size
        independentBlocks = flags[Flags.independentBlocks]
        blockChecksums = flags[Flags.blockChecksums]
        contentChecksum = flags[Flags.contentChecksum]
        hasDictionary = flags[Flags.hasDictionaryID]
        blockMaximum = 1 &<< (2 &* sizeCode &+ 8)
        if flags[Flags.hasContentSize] {
            let stated = UInt64(littleEndian: bytes.load(fromByteOffset: 6, as: UInt64.self))
            contentSize = stated > UInt64(Int.max) ? Int.max : Int(stated)
        } else {
            contentSize = nil
        }
    }
}

/// Runs of one LZ4 frame's independent blocks, decoded on their own.
package enum LZ4FrameBlocks {
    /// The room a run's output needs past what it decodes to, so its last block's literals and matches copy 16 bytes at
    /// a time to its end.
    package static var slack: Int { LZCopy.overrun }

    /// The most an independent compressed block of `size` bytes decodes to (as ``LZ4Decoder`` reads blocks).
    ///
    /// Output past the input's length comes only from match lengths, whose continuation bytes add at most 255 each;
    /// a block's first match needs a literal before it (its offset reaches into the block's own output, at least 1
    /// byte). So the most is one sequence: a token (1 literal, match nibble 15), the literal, a 2-byte offset of 1, and
    /// `size - 4` continuation bytes, the last below 255 (or the length would go on): 1 + (4 + 15 + 255 × (size − 5) +
    /// 254) = 255 × size − 1,001 for `size` ≥ 4 (4 bytes: a match of 4 + 14, no continuation: 19). A second sequence
    /// spends 3 bytes for at most 19 where continuation bytes give 765. Under 4 bytes, literals alone: `size − 1`.
    package static func maximumDecodedSize(compressedSize size: Int) -> Int {
        size >= 4 ? 255 &* size &- 1001 : max(0, size &- 1)
    }

    /// The most a block whose header word is `value` decodes to in a frame of `blockMaximum` blocks: a stored block's
    /// size, a compressed one's ``maximumDecodedSize(compressedSize:)`` up to the frame's largest block.
    package static func decodedBound(header value: UInt32, blockMaximum: Int) -> Int {
        let size = Int(value & 0x7FFF_FFFF)
        return value & 0x8000_0000 != 0 ? size : min(blockMaximum, maximumDecodedSize(compressedSize: size))
    }

    /// Decodes a run of one frame's independent blocks (each a 4-byte size, its top bit set for stored bytes, the
    /// block, and its XXH32 when the frame has block checksums), through the end of `input` or the frame's end mark
    /// (what follows it, the content checksum, is the caller's), into `output`, each block where the one before it
    /// ended.
    ///
    /// `output` may be larger than the run decodes to: its room past each block lets the block's copies run 16 bytes at a
    /// time (``slack`` past the last).
    ///
    /// - Returns: The bytes written.
    /// - Throws: As ``LZ4FrameDecoder`` reads the same blocks: ``BytesError/invalidValue`` for a block larger than
    ///   `blockMaximum` (stated or decoded) or corrupt; ``BytesError/checksumMismatch`` for a block checksum that fails;
    ///   ``BytesError/insufficientData`` if `input` ends inside a block; ``BytesError/insufficientCapacity`` if
    ///   `output` has too little room.
    @unsafe
    package static func decodeIndependent(
        _ input: UnsafeRawBufferPointer, blockMaximum: Int, blockChecksums: Bool, into output: UnsafeMutableRawBufferPointer
    ) throws(BytesError) -> Int {
        let count = input.count
        guard count > 0 else { return 0 }
        // Unsafe: loads from the input and stores into the output. Safe: every header and block is checked to be within
        // `count` before it's read; each block's output stops at `capacity` (its copies at the output's end), and a
        // block decodes from its own start (`base`): independent.
        guard let start = input.baseAddress, let out = output.baseAddress else { throw .insufficientCapacity }
        let capacity = output.count
        let checksumSize = blockChecksums ? 4 : 0
        var position = 0
        var end = 0
        while count &- position >= 4 {
            let value = UInt32(littleEndian: unsafe (start + position).loadUnaligned(as: UInt32.self))
            position &+= 4
            if value == 0 { return end } // The frame's end mark.
            let size = Int(value & 0x7FFF_FFFF)
            guard size <= blockMaximum else { throw .invalidValue }
            guard size &+ checksumSize <= count &- position else { throw .insufficientData }
            let data = unsafe start + position
            if blockChecksums {
                let stored = UInt32(littleEndian: unsafe (data + size).loadUnaligned(as: UInt32.self))
                guard unsafe XXHash32.hash(RawSpan(_unsafeStart: data, byteCount: size)) == stored else { throw .checksumMismatch }
            }
            if value & 0x8000_0000 != 0 {
                guard size <= capacity &- end else { throw .insufficientCapacity }
                unsafe LZCopy.exact(out + end, data, size)
                end &+= size
            } else {
                let target = unsafe out + end
                let room = min(blockMaximum, capacity &- end)
                do throws(BytesError) {
                    let reached = try unsafe LZ4Decoder.decodeBlock(
                        data, inputEnd: data + size, inputLimit: start + count,
                        base: target, output: target, outputEnd: target + room, outputLimit: out + capacity
                    )
                    end &+= unsafe reached - target
                } catch .insufficientCapacity {
                    if room < blockMaximum { throw .insufficientCapacity }
                    throw .invalidValue // Past the frame's largest block.
                } catch {
                    throw .invalidValue
                }
            }
            position &+= size &+ checksumSize
        }
        guard position == count else { throw .insufficientData }
        return end
    }
}

/// `.lz4` frames decoded in order into a caller's buffers, each after the 64 KiB that its matches may reach, with their
/// contents' checksums left to the caller: for a decoder that has another task hash what it wrote (BytesCompressionAsync's
/// `HashedLZ4Source`). ``LZ4FrameDecoder``, which it wraps, hashes as it decodes.
@safe
package struct LZ4FrameStream: ~Copyable, Sendable {
    /// How far back a block's matches reach: the bytes to keep before what's decoded next.
    package static var historySize: Int { LZ4FrameDecoder.historySize }
    /// The bytes to read at a time: a call collects a block that its input ends in, a copy, so several of them.
    package static func inputCapacity(blockMaximum: Int) -> Int { max(2 << 20, blockMaximum) }

    /// What a call did.
    package struct Step: Sendable {
        package var consumed: Int
        package var produced: Int
        /// ``TransformStatus/finished`` at a frame's end (``endedFrame``), or between frames with all the input consumed;
        /// ``TransformStatus/needsInput`` inside one; ``TransformStatus/needsOutput`` when the buffer is full, or the next
        /// block didn't fit it: called again with the same buffer, it's decoded apart and delivered over several.
        package var status: TransformStatus
        /// The call stopped at a frame's end: what it produced is that frame's.
        package var endedFrame: Bool
        /// Whether what it produced (one frame's, always) goes into a content checksum.
        package var isHashed: Bool
        /// The content checksum that a frame ended with, if it has one.
        package var checksum: UInt32?
    }

    private var decoder = LZ4FrameDecoder(leavingContentChecksums: true)

    package init() {}

    /// Decodes what it can of `input` into `buffer`, after its first `historyCount` bytes: the latest output, at least its
    /// last ``historySize`` bytes, or (before it all) bytes that aren't output, which no match reaches: a frame's matches
    /// are checked against its own bytes so far.
    ///
    /// - Throws: As ``LZ4FrameDecoder/decompress(_:into:historyCount:)``, but for content checksums, which aren't compared.
    package mutating func decode(_ input: RawSpan, into buffer: inout MutableRawSpan, historyCount: Int) throws(BytesError) -> Step {
        let progress = try decoder.decompress(input, into: &buffer, historyCount: historyCount)
        return Step(
            consumed: progress.consumed, produced: progress.produced, status: progress.status, endedFrame: decoder.endedFrame,
            isHashed: decoder.hashesContent, checksum: decoder.contentChecksum
        )
    }
}
