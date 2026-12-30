//
//  PNGSource.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression

extension PNGDecoder {
    /// An image's data as it's inflated: from the file's `IDAT` chunks into a buffer that holds the last 32 KB, for matches, and what
    /// hasn't been unfiltered.
    ///
    /// A single chunk is inflated from the file. The data of several is gathered first: the inflater's fast loop stops 32 bytes before
    /// its input does, which chunks of 8 KB would make it do all the time.
    struct Source: ~Copyable, ~Escapable {
        private static var historyByteCount: Int { 32768 }
        private static var stagedByteCount: Int { 128 << 10 }
        /// Room beyond the image, so that the inflater's fast loop goes to its end. A stream that uses it is too long.
        private static var excess: Int { 512 }

        private let file: RawSpan
        private let verifiesChecksums: Bool
        /// Inflated bytes that aren't there yet.
        private var remaining: Int
        /// Bytes of ``inflated`` to inflate into.
        let capacity: Int
        var inflated: RawStorage?
        /// The first inflated byte that isn't unfiltered, and the end of them.
        var start = 0
        private var end = 0
        private var isFinished = false

        /// The chunk whose data comes next, what's left of it, and its checksum so far.
        private var chunk: PNGChunk?
        private var isChunkWhole = false
        private var chunkPosition = 0
        private var checksum = CRC32()
        private var isLastChunk = false
        /// What's wrong with a chunk after the data that's gathered: told when that has been inflated, and its rows are out.
        private(set) var failure: BytesError?
        /// The compressed bytes to inflate next: of the file, or of `staged`.
        private var staged: RawStorage?
        private var input = 0..<0

        @_lifetime(copy file)
        init(_ file: RawSpan, firstChunk: Int, total: Int, groupByteCount: Int, verifiesChecksums: Bool) {
            self.file = file
            self.verifiesChecksums = verifiesChecksums
            remaining = total
            // Two groups, and as much as makes steps worth their start; or all of a small image.
            let room = max(2 &* groupByteCount, 192 << 10)
            capacity = min(total, Self.historyByteCount &+ room) &+ Self.excess
            chunkPosition = firstChunk
        }

        var storage: RawStorage {
            guard let inflated else { preconditionFailure("A source without its buffer") }
            return inflated
        }

        /// Inflated bytes that aren't unfiltered.
        var available: Int { end &- start }

        /// Finds the data of the first chunk, and whether there are more.
        mutating func begin(_ storage: inout RawStorage?) throws(BytesError) {
            let (first, isWhole) = try PNGChunk.imageData(file, at: chunkPosition)
            let hasMore = isWhole && file.byteCount &- first.end >= 8
                ? try PNGChunk.word(file, at: first.end &+ 4) == PNGChunk.Kind.imageData.rawValue : false
            if hasMore {
                let staged = PNGDecoder.storage(&storage, Self.stagedByteCount)
                self.staged = staged
                chunk = first
                isChunkWhole = true
                chunkPosition = first.contents.lowerBound
                try beginChunk()
            } else {
                if !isWhole {
                    failure = .insufficientData
                } else if verifiesChecksums, try !first.isIntact(in: file) {
                    throw .checksumMismatch
                }
                input = first.contents
                isLastChunk = true
            }
            guard !verifiesChecksums else { return }
            // Without a check it's a raw stream after zlib's two bytes.
            if hasMore { try stage() }
            guard input.count >= 2 else { throw failure ?? .insufficientData }
            // As the inflater has it with checksums: DEFLATE, a window of at most 32 KB, the check bits; and no preset dictionary.
            let header = try compressedWord()
            guard header >> 8 & 15 == 8, header >> 12 <= 7, header % 31 == 0 else { throw .invalidValue }
            guard header & 0x20 == 0 else { throw .unsupported }
            input = (input.lowerBound &+ 2)..<input.upperBound
        }

        private func compressedWord() throws(BytesError) -> Int {
            if let staged {
                let bytes = staged.bytes(input)
                return try Int(PNGChunk.byte(bytes, at: 0)) &<< 8 | Int(PNGChunk.byte(bytes, at: 1))
            }
            return try Int(PNGChunk.byte(file, at: input.lowerBound)) &<< 8 | Int(PNGChunk.byte(file, at: input.lowerBound &+ 1))
        }

        /// Its checksum is of its type, too.
        private mutating func beginChunk() throws(BytesError) {
            checksum = CRC32()
            if verifiesChecksums { checksum.update(file.extracting((chunkPosition &- 4)..<chunkPosition)) }
        }

        /// Moves what's left of the staged bytes to the front, and adds from the chunks what fits: up to the first that's damaged or cut
        /// off, which ``failure`` then says.
        ///
        /// - Returns: Whether there was any more.
        @discardableResult
        private mutating func stage() throws(BytesError) -> Bool {
            guard let staged, !isLastChunk else { return false }
            let left = input.count
            // Unsafe: addresses in the storage. Safe: `input` is in it; the move may overlap.
            unsafe staged.pointer(0).copyMemory(from: staged.pointer(input.lowerBound), byteCount: left)
            var count = left
            while count < Self.stagedByteCount, let current = chunk {
                let part = min(current.contents.upperBound &- chunkPosition, Self.stagedByteCount &- count)
                let bytes = file.extracting(chunkPosition..<(chunkPosition &+ part))
                if verifiesChecksums { checksum.update(bytes) }
                // Unsafe: addresses. Safe: `part` bytes are in the span, and there's room for them in the storage (both by its size).
                bytes.withUnsafeBytes { source in
                    if let address = source.baseAddress { unsafe staged.pointer(count).copyMemory(from: address, byteCount: part) }
                }
                count &+= part
                chunkPosition &+= part
                guard chunkPosition == current.contents.upperBound else { break }
                guard isChunkWhole else {
                    fail(.insufficientData)
                    break
                }
                if verifiesChecksums, try checksum.value != PNGChunk.word(file, at: chunkPosition) {
                    // Without what's here of the chunk; more may have been inflated already.
                    count = max(left, count &- current.contents.count)
                    fail(.checksumMismatch)
                    break
                }
                // The next one, if it's the image's too. A file that ends here has no more data.
                if file.byteCount &- current.end >= 8, try PNGChunk.word(file, at: current.end &+ 4) == PNGChunk.Kind.imageData.rawValue {
                    let (next, isWhole) = try PNGChunk.imageData(file, at: current.end)
                    chunk = next
                    isChunkWhole = isWhole
                    chunkPosition = next.contents.lowerBound
                    try beginChunk()
                } else {
                    chunk = nil
                    isLastChunk = true
                }
            }
            input = 0..<count
            return count > left
        }

        private mutating func fail(_ error: BytesError) {
            failure = error
            chunk = nil
            isLastChunk = true
        }

        /// Inflates until `count` bytes are available, and on to the end of the room. Fewer are only if the data ends: ``failure`` says why,
        /// if the file's chunks do.
        mutating func fill(_ count: Int, _ inflater: inout DeflateDecoder) throws(BytesError) {
            guard available < count, !isFinished else { return }
            if capacity &- end < max(count, Self.stagedByteCount / 4), remaining > capacity &- end {
                // The next matches reach 32 KB back from the end.
                let kept = max(available, min(end, Self.historyByteCount))
                let from = end &- kept
                if from > 0 {
                    // Unsafe: addresses in the storage. Safe: both ranges are in it; they may overlap.
                    unsafe storage.pointer(0).copyMemory(from: storage.pointer(from), byteCount: kept)
                    start &-= from
                    end = kept
                }
            }
            while available < count {
                let progress = try inflate(&inflater)
                switch progress {
                case .finished:
                    isFinished = true
                    return
                case .needsInput:
                    // Not before it's needed: what's there is worth decoding, whatever comes next.
                    guard available < count, try stage() else { return }
                case .needsOutput:
                    // It's full: that's more than asked for, by the capacity; or the stream is longer than the image.
                    return
                }
            }
        }

        private mutating func inflate(_ inflater: inout DeflateDecoder) throws(BytesError) -> TransformStatus {
            let room = min(capacity, end &+ remaining &+ Self.excess)
            let storage = storage
            let history = end
            func decompress(_ bytes: RawSpan) throws(BytesError) -> TransformProgress {
                // Unsafe: the storage's bytes to write. Safe: they're this decoder's alone, and nobody reads them meanwhile.
                try unsafe storage.withMutableBytes(0..<room) { buffer throws(BytesError) in
                    try inflater.decompress(bytes, into: &buffer, historyCount: history)
                }
            }
            let progress = if let staged { try decompress(staged.bytes(input)) } else { try decompress(file.extracting(input)) }
            input = (input.lowerBound &+ progress.consumed)..<input.upperBound
            end &+= progress.produced
            remaining &-= progress.produced
            return progress.status
        }

        /// After the last row: goes on to the stream's end for its checksum.
        mutating func finish(_ inflater: inout DeflateDecoder, _ warnings: inout PNGInfo.Warnings) throws(BytesError) {
            while !isFinished, remaining >= 0 {
                switch try inflate(&inflater) {
                case .finished: isFinished = true
                case .needsInput:
                    guard try stage() else {
                        if let failure { throw failure }
                        warnings.insert(.missingChecksum)
                        return
                    }
                case .needsOutput:
                    warnings.insert(.excessImageData)
                    return
                }
            }
            if let failure { throw failure }
            if remaining < 0 { warnings.insert(.excessImageData) }
        }
    }
}
