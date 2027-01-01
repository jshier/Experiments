package import Bytes

// An `.xz` file's blocks located from its indexes, read from the end (as `xz --list` reads them), and each block
// decoded on its own: what decoding a multi-block file in parallel needs (BytesCompressionAsync's
// `ParallelStreamSource`). Every check the streaming decoder makes is made here too, split between the two: the
// streams' headers, footers, indexes, and padding when the blocks are located; each block's header, sizes against its
// index record, padding, and check when it's decoded.

/// Where one block of an `.xz` file is, and what it decodes to, from its stream's index.
package struct XZBlockLocation: Sendable, Hashable {
    /// Where the block's header starts, from the start of the file.
    package var offset: Int
    /// Its header, compressed data, and check: the index's record (the block's bytes are this rounded up to 4).
    package var unpaddedSize: Int
    /// What it decodes to: the index's record.
    package var uncompressedSize: Int
    /// Its stream's check (the stream flags' check type).
    package var check: XZCheck

    /// The block's bytes, header through check, padding included.
    package var storedSize: Int { (unpaddedSize &+ 3) & ~3 }

    package init(offset: Int, unpaddedSize: Int, uncompressedSize: Int, check: XZCheck) {
        self.offset = offset
        self.unpaddedSize = unpaddedSize
        self.uncompressedSize = uncompressedSize
        self.check = check
    }
}

/// Reads an `.xz` file's streams from its end: stream padding, each footer, its index, and its header, giving every
/// block's place and sizes.
package enum XZBlockIndex {
    /// Every block of the `.xz` file of `fileSize` bytes, in order, from its streams' indexes; `nil` if anything
    /// doesn't check out (a footer's or index's CRC or magic, an index whose records don't fill its stream exactly to a
    /// valid stream header, padding that isn't a multiple of 4 zeros, a stream before the file's start), or an index
    /// is larger than `maximumIndexSize` (2 MiB by default: about 250,000 blocks, a 250 GB file of `xz -T0 -1`'s 1 MiB
    /// blocks; a hostile index can't make the list large): a decoder reading the file in order then reports what's
    /// wrong.
    ///
    /// The checks are the streaming decoder's (``XZDecoder``): what it checks of the blocks themselves (their headers,
    /// sizes against the records, padding, checks) is left to decoding each one
    /// (``LZMA2Decoder/decodeXZBlock(_:unpaddedSize:check:into:)``).
    ///
    /// - Parameter read: Reads `count` bytes at an offset of the file into the array (replacing its contents), or
    ///   returns `false` if it can't.
    package static func locate(
        fileSize: Int, maximumIndexSize: Int = 2 << 20, read: (_ offset: Int, _ count: Int, _ into: inout [UInt8]) -> Bool
    ) -> [XZBlockLocation]? {
        var streams: [[XZBlockLocation]] = []
        var buffer: [UInt8] = []
        var end = fileSize
        // Every part is a multiple of 4 bytes, so only a file of such a size can end at its first stream's start.
        while end > 0 {
            // Stream padding: zeros, four at a time, read back from the end a page at a time.
            while end >= 4 {
                let count = min(end, 4_096) & ~3
                guard read(end &- count, count, &buffer), buffer.count == count else { return nil }
                var zeros = 0
                while zeros < count, buffer.span.bytes.load(fromByteOffset: count &- zeros &- 4, as: UInt32.self) == 0 {
                    zeros &+= 4
                }
                end &-= zeros
                if zeros < count { break }
            }
            guard end >= 2 &* XZ.headerSize else { return nil }
            // The footer: its CRC, the index's size, the flags, "YZ".
            guard read(end &- XZ.headerSize, XZ.headerSize, &buffer), buffer.count == XZ.headerSize,
                  let (checkType, indexSize) = footer(buffer.span.bytes)
            else { return nil }
            guard indexSize <= maximumIndexSize, indexSize <= end &- 2 &* XZ.headerSize else { return nil }
            let indexStart = end &- XZ.headerSize &- indexSize
            guard read(indexStart, indexSize, &buffer), buffer.count == indexSize, let records = records(buffer.span.bytes) else { return nil }
            // The blocks fill the stream from its header to the index exactly.
            var blocksSize = 0
            for record in records {
                blocksSize &+= (record.unpadded &+ 3) & ~3
                guard blocksSize <= indexStart else { return nil }
            }
            let streamStart = indexStart &- blocksSize &- XZ.headerSize
            guard streamStart >= 0, read(streamStart, XZ.headerSize, &buffer), buffer.count == XZ.headerSize, let check = try? XZ.streamHeader(buffer.span.bytes), check.rawValue == checkType else { return nil }
            var blocks: [XZBlockLocation] = []
            blocks.reserveCapacity(records.count)
            var offset = streamStart &+ XZ.headerSize
            for record in records {
                blocks.append(XZBlockLocation(offset: offset, unpaddedSize: record.unpadded, uncompressedSize: record.uncompressed, check: check))
                offset &+= (record.unpadded &+ 3) & ~3
            }
            streams.append(blocks)
            end = streamStart
        }
        guard !streams.isEmpty else { return nil }
        // Most files are one stream: its blocks as they are. Several: in file order, in one array of their total (joined
        // lazily, it grew as it went).
        if streams.count == 1 { return streams[0] }
        var all: [XZBlockLocation] = []
        all.reserveCapacity(streams.reduce(0) { $0 &+ $1.count })
        for blocks in streams.reversed() {
            all.append(contentsOf: blocks)
        }
        return all
    }

    /// A stream footer's check type and index size, if its magic, CRC, and reserved flags check out.
    static func footer(_ footer: RawSpan) -> (checkType: UInt8, indexSize: Int)? {
        guard let parsed = try? XZStreamFooter(footer) else { return nil }
        return (parsed.checkType, parsed.indexSize)
    }

    /// The records of the index in `index` (all of it: indicator through CRC), checked as the streaming decoder checks
    /// them: the indicator, minimal integers, zero padding to 4 bytes, the CRC-32, and nothing after it.
    static func records(_ index: RawSpan) -> [(unpadded: Int, uncompressed: Int)]? {
        guard index.byteCount >= 8 else { return nil }
        var reader = LittleEndianBytesReader(index)
        let start = reader.position
        guard (try? reader.expect(0 as Byte)) != nil, // The indicator.
              let count = try? reader.readXZInteger(), count <= UInt64(index.byteCount / 2)
        else { return nil }
        var records: [(unpadded: Int, uncompressed: Int)] = []
        records.reserveCapacity(Int(count))
        // The stream's totals, bounded as each record's is: callers sum the sizes (a forged index of five records near
        // the bound overflowed the parallel source's checked sum, a trap).
        var unpaddedTotal: UInt64 = 0, uncompressedTotal: UInt64 = 0
        for _ in 0..<count {
            guard let record = try? reader.readXZIndexRecord(),
                  // A block holds at least an 8-byte header and LZMA2's end marker; sizes past `Int`'s quarter aren't
                  // a file's.
                  record.unpadded >= 9, record.unpadded <= UInt64(Int.max / 4) &- unpaddedTotal,
                  record.uncompressed <= UInt64(Int.max / 4) &- uncompressedTotal
            else { return nil }
            unpaddedTotal &+= record.unpadded
            uncompressedTotal &+= record.uncompressed
            records.append((Int(record.unpadded), Int(record.uncompressed)))
        }
        guard (try? reader.readXZPadding(byteCount: (0 &- reader.byteOffset) & 3)) != nil,
              let crc = try? reader.peek(UInt32.self), (try? reader.expectChecksum(CRC32.self, since: start, equals: crc)) != nil,
              reader.remainingByteCount == 4
        else { return nil }
        return records
    }
}

package extension XZDecoder {
    /// The most bytes a block's header takes.
    static var maximumBlockHeaderSize: Int { 1_024 }

    /// The dictionary of a block, by its `header` (as many of the block's first bytes as a header may take, or all it has); `nil` for one that can't be read.
    static func dictionarySize(ofBlock header: RawSpan) -> Int? {
        guard header.byteCount > 0 else { return nil }
        let size = (Int(header.byte(at: 0)) &+ 1) &* 4
        guard size > 4, size <= header.byteCount else { return nil }
        return (try? XZ.blockHeader(header, headerSize: size))?.dictionarySize
    }
}

package extension LZMA2Decoder {
    /// Decodes one `.xz` block on its own, as ``XZBlockIndex/locate(fileSize:maximumIndexSize:read:)`` located it:
    /// its header (CRC-32, flags, sizes, LZMA2 alone), its LZMA2 data straight into `output`, its padding, and its
    /// check (CRC-32 or CRC-64; SHA-256 read but not verified, as ``XZDecoder``).
    ///
    /// - Parameters:
    ///   - block: The block's bytes, header through check (its record's unpadded size rounded up to 4).
    ///   - unpaddedSize: Its index record's unpadded size.
    ///   - check: Its stream's check.
    ///   - output: Exactly its record's uncompressed size.
    /// - Throws: ``BytesError/mismatch`` for a block whose sizes differ from its record (or its header's own);
    ///   the streaming decoder's errors otherwise (``BytesError/checksumMismatch``, ``BytesError/invalidValue``,
    ///   ``BytesError/unsupported``, ``BytesError/insufficientData``).
    @unsafe
    mutating func decodeXZBlock(
        _ block: RawSpan, unpaddedSize: Int, check: XZCheck, into output: UnsafeMutableRawBufferPointer
    ) throws(BytesError) {
        guard block.byteCount > 0 else { throw .insufficientData }
        let sizeByte = Int(block.byte(at: 0))
        // The index's indicator where its record says a block is.
        guard sizeByte != 0 else { throw .mismatch }
        let result: (consumed: Int, unpadded: Int, end: Int)
        do throws(BytesError) {
            // Unsafe: the output's base address (a placeholder for an empty output, never written: its capacity is 0).
            let base = unsafe (output.baseAddress ?? UnsafeMutableRawPointer(bitPattern: 1)!).assumingMemoryBound(to: UInt8.self)
            result = try unsafe decodeBlock(
                block, headerSize: (sizeByte &+ 1) &* 4, check: check, output: base, start: 0, capacity: output.count
            )
        } catch .insufficientCapacity {
            // More than the record says: the streaming decoder finds the index disagreeing.
            throw .mismatch
        }
        guard result.unpadded == unpaddedSize, result.end == output.count, result.consumed == block.byteCount else { throw .mismatch }
    }
}
