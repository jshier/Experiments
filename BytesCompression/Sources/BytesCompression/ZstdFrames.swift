import Bytes

// A Zstandard file's frames located by walking their headers and block headers, without decoding: what decoding a
// file of several frames in parallel needs (BytesCompressionAsync's `ParallelStreamSource`; pzstd and other
// parallel compressors write one frame per piece, and `cat` joins `.zst` files). Each frame decodes on its own
// (``ZstdDecoder/decompressAll(_:into:)``); skippable frames are skipped.

/// Where one Zstandard frame is in a file, and what it decodes to.
package struct ZstdFrameLocation: Sendable, Hashable {
    /// Where the frame's magic number is, from the start of the file.
    package var offset: Int
    /// Its bytes: header, blocks, and checksum.
    package var size: Int
    /// What its header says it decodes to, if it says.
    package var contentSize: Int?
    /// The most it decodes to: its content size, or its raw and RLE blocks' sizes plus its compressed blocks' largest.
    package var decodedBound: Int

    package init(offset: Int, size: Int, contentSize: Int?, decodedBound: Int) {
        self.offset = offset
        self.size = size
        self.contentSize = contentSize
        self.decodedBound = decodedBound
    }
}

/// Walks a Zstandard file's frames.
package enum ZstdFrameIndex {
    /// The frames of the Zstandard file of `fileSize` bytes, in order (skippable frames left out); `nil` if anything
    /// isn't a frame or isn't whole (bytes that aren't a frame's magic, a reserved block type, a block or checksum past
    /// the end), a frame needs a dictionary or a window larger than `maximumWindowSize` (the streaming decoder rejects
    /// those), or a frame may decode to more than `maximumFrameSize` (found out after that many bytes' worth of its
    /// blocks): a decoder reading the file in order then decodes it (and reports what's wrong).
    ///
    /// Reads each frame's header and its blocks' 3-byte headers, skipping their contents.
    ///
    /// - Parameters:
    ///   - frameLimit: Stops after this many frames (without checking what follows them).
    ///   - read: Reads `count` bytes at an offset of the file into the array (replacing its contents), or returns
    ///     `false` if it can't.
    package static func locate(
        fileSize: Int, maximumFrameSize: Int, maximumWindowSize: Int = ZstdDecoder.defaultMaximumWindowSize, stoppingAfter frameLimit: Int = .max,
        read: (_ offset: Int, _ count: Int, _ into: inout [UInt8]) -> Bool
    ) -> [ZstdFrameLocation]? {
        var frames: [ZstdFrameLocation] = []
        // Reserved for a few frames (the parallel source asks for 2), or the limit if smaller: growth from empty was 2
        // mallocs for the first frames.
        frames.reserveCapacity(min(frameLimit, 16))
        var buffer: [UInt8] = []
        var position = 0
        while position < fileSize, frames.count < frameLimit {
            let headerCount = min(18, fileSize &- position)
            guard read(position, headerCount, &buffer), buffer.count == headerCount, let header = try? ZstdFrameHeader.parse(buffer.span.bytes) else { return nil }
            if header.isSkippable {
                let size = Int(header.contentSize ?? 0)
                guard size <= fileSize &- position &- 8 else { return nil }
                position &+= 8 &+ size
                continue
            }
            guard header.dictionaryID == 0, header.windowSize <= UInt64(maximumWindowSize) else { return nil }
            let contentSize = header.contentSize.flatMap { $0 <= UInt64(maximumFrameSize) ? Int($0) : nil }
            if header.contentSize != nil, contentSize == nil { return nil }
            let start = position
            position &+= header.headerSize
            let blockMaximum = header.blockSizeMaximum
            var bound = 0
            while true {
                guard fileSize &- position >= 3, read(position, 3, &buffer), buffer.count == 3 else { return nil }
                let blockHeader = ZstdBlockHeader(rawValue: Int(buffer[0]) | Int(buffer[1]) &<< 8 | Int(buffer[2]) &<< 16)
                position &+= 3
                let size = blockHeader.size
                switch blockHeader.type {
                case 0: // Raw.
                    guard size <= blockMaximum, size <= fileSize &- position else { return nil }
                    position &+= size
                    bound &+= size
                case 1: // RLE.
                    guard size <= blockMaximum, fileSize &- position >= 1 else { return nil }
                    position &+= 1
                    bound &+= size
                case 2: // Compressed.
                    guard size <= fileSize &- position else { return nil }
                    position &+= size
                    bound &+= blockMaximum
                default:
                    return nil
                }
                // Past the limit: decoded in order instead (and a single large frame is found out early).
                guard bound <= maximumFrameSize || (contentSize.map { $0 <= maximumFrameSize } ?? false) else { return nil }
                if blockHeader.isLast { break }
            }
            if header.hasChecksum {
                guard fileSize &- position >= 4 else { return nil }
                position &+= 4
            }
            frames.append(ZstdFrameLocation(offset: start, size: position &- start, contentSize: contentSize, decodedBound: contentSize.map { min($0, bound) } ?? bound))
        }
        return frames
    }
}
