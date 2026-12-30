//
//  ParallelData.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression

extension PNGDecoder {
    /// Compressed bytes for which more than one thread is worth waking.
    static var leastParallelByteCount: Int { 192 << 10 }
    /// The most that may be left of a piece's rows for the next one, which it's copied to.
    static var mostLeftoverByteCount: Int { 1 << 20 }

    /// Decodes the image's data on several threads, if there's enough of it, and nothing at all is wrong with it.
    ///
    /// - Returns: Whether the image is complete, and all its checksums right. If not, some of its rows may be written.
    mutating func inflateTogether(_ file: RawSpan, _ info: PNGInfo, total: Int, groupByteCount: Int, _ sink: inout RowSink, stopping signal: StopSignal?) -> Bool {
        let leftoverByteCount = groupByteCount &+ RowGroups.slack
        guard file.byteCount &- info.imageDataStart >= Self.leastParallelByteCount, leftoverByteCount <= Self.mostLeftoverByteCount, let data = gather(file, at: info.imageDataStart, stopping: signal) else { return false }
        guard data.isStaged, let storage = staged else {
            return inflateTogether(file.extracting(data.range), total: total, leftoverByteCount: leftoverByteCount, &sink, stopping: signal)
        }
        return inflateTogether(storage.bytes(data.range), total: total, leftoverByteCount: leftoverByteCount, &sink, stopping: signal)
    }

    private mutating func inflateTogether(_ stream: RawSpan, total: Int, leftoverByteCount: Int, _ sink: inout RowSink, stopping signal: StopSignal?) -> Bool {
        guard stream.byteCount >= Self.leastParallelByteCount, let word = try? PNGChunk.word(stream, at: 0) else { return false }
        // zlib's header: DEFLATE, a window of at most 32 KB, the check bits; and no preset dictionary.
        let header = word >> 16
        guard header >> 8 & 15 == 8, header >> 12 <= 7, header % 31 == 0, header & 0x20 == 0 else { return false }

        // What remains at the data's end is copied to where there's room after it.
        let last = Self.storage(&inflated, 2 &* leftoverByteCount)
        var remaining = total
        var inflater = parallelInflater.take() ?? ParallelInflater(lanes: lanes)
        let end = inflater.decompress(
            stream.extracting(2...), expecting: total, leftoverByteCount: leftoverByteCount, checksAdler32: verifiesChecksums
        ) { bytes in
            bytes.withUnsafeBytes { buffer in
                var used = 0
                while !sink.isComplete {
                    if let signal, signal.isStopped { return nil }
                    let count = sink.wantedRowCount
                    let byteCount = count &* sink.step
                    // (A kernel reads a whole group and more, whatever it's asked for.)
                    if buffer.count &- used >= leftoverByteCount {
                        // Unsafe: an address in the bytes. Safe: after it there are a group's and the slack.
                        guard (try? unsafe sink.take(buffer.baseAddress.unsafelyUnwrapped + used, count)) != nil else { return nil }
                    } else if buffer.count &- used == remaining {
                        guard byteCount <= remaining else { return nil }
                        // Unsafe: addresses. Safe: the bytes are there, fewer than half of the storage has, so after them there's room for a group and the slack.
                        unsafe last.pointer(0).copyMemory(from: buffer.baseAddress.unsafelyUnwrapped + used, byteCount: byteCount)
                        guard (try? unsafe sink.take(last.pointer(0), count)) != nil else { return nil }
                    } else {
                        break
                    }
                    used &+= byteCount
                    remaining &-= byteCount
                }
                return used
            }
        }
        let count = inflater.pieceCount
        parallelInflater = consume inflater
        guard let end, sink.isComplete else { return false }
        if verifiesChecksums {
            guard let expected = try? PNGChunk.word(stream, at: 2 &+ end.consumed), expected == end.adler32 else { return false }
        }
        pieceCount = count
        return true
    }

    /// Finds the image's data, in one piece: the file's only chunk of it, or all of them copied together.
    ///
    /// - Returns: Where it is, in the file or in ``staged``; `nil` if a chunk is cut off or damaged.
    private mutating func gather(_ file: RawSpan, at position: Int, stopping signal: StopSignal?) -> (range: Range<Int>, isStaged: Bool)? {
        /// The chunk at `position`, if it's the image's, and whole.
        func chunk(_ position: Int) -> PNGChunk?? {
            guard file.byteCount &- position >= 8, let type = try? PNGChunk.word(file, at: position &+ 4), type == PNGChunk.Kind.imageData.rawValue else { return .some(nil) }
            guard let (chunk, isWhole) = try? PNGChunk.imageData(file, at: position), isWhole else { return nil }
            return chunk
        }
        guard case let first?? = chunk(position) else { return nil }
        // How much there is, before anything is allocated for it.
        var total = first.contents.count, end = first.end, count = 1
        while true {
            guard let next = chunk(end) else { return nil }
            guard let next else { break }
            total &+= next.contents.count
            end = next.end
            count &+= 1
        }
        if count == 1 {
            guard !verifiesChecksums || (try? first.isIntact(in: file)) == true else { return nil }
            return (first.contents, false)
        }
        guard total >= Self.leastParallelByteCount else { return nil }
        let storage = Self.storage(&staged, total)
        var (next, filled) = (position, 0)
        while next < end, case let current?? = chunk(next) {
            if let signal, signal.isStopped { return nil }
            guard !verifiesChecksums || (try? current.isIntact(in: file)) == true else { return nil }
            file.extracting(current.contents).withUnsafeBytes { bytes in
                // Unsafe: an address in the storage. Safe: it has room for all chunks.
                if let address = bytes.baseAddress { unsafe storage.pointer(filled).copyMemory(from: address, byteCount: bytes.count) }
            }
            filled &+= current.contents.count
            next = current.end
        }
        return (0..<filled, true)
    }
}
