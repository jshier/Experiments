//
//  ParallelInflaterTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesCompression
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Dispatch
import Synchronization
import Testing

@Suite struct ParallelInflaterTests {
    /// Small pieces, so that small streams have many.
    static func sizes(window: Int = 4 << 10, output: Int = 64 << 10, notes: Int = 8 << 10, candidates: Int = 1024) -> ParallelInflater.Sizes {
        var sizes = ParallelInflater.Sizes()
        (sizes.window, sizes.leastWindow, sizes.output, sizes.notes, sizes.candidates) = (window, window, output, notes, candidates)
        return sizes
    }

    /// Decodes with somebody who uses up only whole records of `record` bytes.
    static func decode(
        _ inflater: inout ParallelInflater, _ stream: [UInt8], expecting count: Int, record: Int = 1, checksAdler32: Bool = true
    ) -> (end: ParallelInflater.End?, output: [UInt8]) {
        var output: [UInt8] = []
        output.reserveCapacity(count)
        var given = 0
        let end = inflater.decompress(stream.span.bytes, expecting: count, leftoverByteCount: record - 1, checksAdler32: checksAdler32) { bytes in
            let used = bytes.byteCount / record * record
            output.append(contentsOf: bytes.extracting(0..<used).withUnsafeBytes { Array($0) })
            given += used
            // The last ones, which are no record.
            if given + bytes.byteCount - used == count {
                output.append(contentsOf: bytes.extracting(used...).withUnsafeBytes { Array($0) })
                return bytes.byteCount
            }
            return used
        }
        return (end, output)
    }

    static let text = SampleBytes.text(300_000, seed: 3)
    static let random = { () -> [UInt8] in
        var rng = SplitMix64(seed: 5)
        return (0..<100_000).map { _ in UInt8.random(in: 0...255, using: &rng) }
    }()

    /// Rows that repeat what's above them with changes, as an image's do: few bytes ever stop depending on the first ones.
    static let rows = { () -> [UInt8] in
        var rng = SplitMix64(seed: 7)
        var bytes = (0..<3001).map { _ in UInt8.random(in: 0...255, using: &rng) }
        while bytes.count < 400_000 {
            let start = bytes.count - 3001
            for index in 0..<3001 { bytes.append(UInt8.random(in: 0..<20, using: &rng) == 0 ? UInt8.random(in: 0...255, using: &rng) : bytes[start + index]) }
        }
        return bytes
    }()

    static let samples: [(name: String, bytes: [UInt8])] = [
        ("text", text), ("random", random), ("rows", rows), ("zeros", [UInt8](repeating: 0, count: 1_000_000)),
        ("zeros between", text + [UInt8](repeating: 0, count: 200_000) + text), ("random and text", random + text + random + rows),
        ("small", Array(text.prefix(100))), ("none", []),
    ]

    static let encodings: [(name: String, encode: @Sendable ([UInt8]) -> [UInt8])] = [
        ("level 0", { Zlib.compress($0, level: 0) }), ("level 1", { Zlib.compress($0, level: 1) }),
        ("level 6", { Zlib.compress($0) }), ("level 9", { Zlib.compress($0, level: 9) }),
        ("Huffman only", { Zlib.compress($0, strategy: Zlib.huffmanOnlyStrategy) }),
        ("fixed", { Zlib.compress($0, strategy: Zlib.fixedStrategy) }),
        ("flushed", { Zlib.compress($0, flushingEvery: 9000, flushes: [Zlib.syncFlush]) }),
    ]

    static func check(lanes: Int, sizes: ParallelInflater.Sizes, record: Int) {
        var inflater = ParallelInflater(lanes: lanes, sizes: sizes)
        for (name, bytes) in samples {
            let adler32 = Adler32.checksum(bytes.span.bytes)
            for (encoding, encode) in encodings {
                let stream = encode(bytes)
                let (end, output) = decode(&inflater, stream + [1, 2, 3], expecting: bytes.count, record: record)
                #expect(end?.consumed == stream.count && end?.adler32 == adler32, "\(name), \(encoding), \(lanes) lanes")
                #expect(output == bytes, "\(name), \(encoding), \(lanes) lanes")
            }
        }
    }

    @Test(arguments: [1, 2, 3, 8])
    func decodesWhatOneThreadDoes(lanes: Int) {
        Self.check(lanes: lanes, sizes: Self.sizes(), record: 1)
    }

    /// Buffers that are always full, few notes, windows in which hardly a block begins; and leftovers.
    @Test func waitsWithFullBuffers() {
        Self.check(lanes: 4, sizes: Self.sizes(window: 1 << 10, output: 64 << 10, notes: 100), record: 1000)
        Self.check(lanes: 5, sizes: Self.sizes(window: 40 << 10, output: 1 << 20, notes: 1), record: 7)
        Self.check(lanes: 3, sizes: Self.sizes(window: 16, output: 65 << 10), record: 33)
    }

    @Test func standardSizesOnLargeStreams() {
        let bytes = Self.rows + Self.text + Self.random + Self.rows + Self.rows
        let stream = Zlib.compress(bytes)
        var inflater = ParallelInflater(lanes: 4)
        let (end, output) = Self.decode(&inflater, stream, expecting: bytes.count)
        #expect(end?.consumed == stream.count && output == bytes)
        #expect(inflater.pieceCount >= stream.count / (128 << 10) / 2, "\(inflater.pieceCount) pieces of \(stream.count) bytes")
    }

    /// It's cut up, wherever blocks begin.
    @Test func putsManyPiecesTogether() {
        let stream = Zlib.compress(Self.rows, level: 1)
        var inflater = ParallelInflater(lanes: 6, sizes: Self.sizes(window: 16 << 10, output: 1 << 20, notes: 100_000))
        for _ in 0..<20 {
            let (end, output) = Self.decode(&inflater, stream, expecting: Self.rows.count)
            #expect(end != nil && output == Self.rows)
            #expect(inflater.pieceCount > stream.count / (16 << 10) / 3, "\(inflater.pieceCount) pieces of \(stream.count) bytes")
        }
    }

    /// Pieces are decoded before what's before them is known, and mended: with one thread, or one after the other, all tests above would pass.
    @Test func decodesAhead() {
        let stream = Zlib.compress(Self.rows, level: 1)
        var inflater = ParallelInflater(lanes: 3, sizes: Self.sizes(window: 16 << 10, output: 1 << 20, notes: 100_000))
        // (A queue of its own for each lane has a thread, whatever the other tests do.)
        let queues = (0..<3).map { DispatchQueue(label: "Lane \($0)") }
        inflater.runsLanes = { count, lane in
            withoutActuallyEscaping(lane) { lane in
                let group = DispatchGroup()
                for queue in queues.prefix(count) { queue.async(group: group) { lane(0) } }
                group.wait()
            }
        }
        for _ in 0..<5 {
            // Who has decoded the first piece goes no further before another thread has decoded one without its history.
            let isAhead = DispatchSemaphore(value: 0)
            let isFirst = Atomic(true)
            inflater.onPiece = { hasUnknownHistory in
                if hasUnknownHistory {
                    isAhead.signal()
                } else if isFirst.exchange(false, ordering: .relaxed) {
                    #expect(isAhead.wait(timeout: .now() + 20) == .success, "Nobody decodes ahead")
                }
            }
            let (end, output) = Self.decode(&inflater, stream, expecting: Self.rows.count)
            #expect(end != nil && output == Self.rows)
            #expect(inflater.mendedPieceCount > 0)
        }
        var alone = ParallelInflater(lanes: 1, sizes: Self.sizes(window: 16 << 10, output: 1 << 20, notes: 100_000))
        #expect(Self.decode(&alone, stream, expecting: Self.rows.count).output == Self.rows)
        #expect(alone.mendedPieceCount == 0)
    }

    // MARK: What isn't right

    @Test func refusesCutStreams() {
        let bytes = Array(Self.text.prefix(150_000))
        let stream = Zlib.compress(bytes)
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes())
        for count in Array(0..<300) + Array(stride(from: 300, to: stream.count - 300, by: 499)) + Array((stream.count - 300)..<stream.count) {
            let (end, output) = Self.decode(&inflater, Array(stream.prefix(count)), expecting: bytes.count)
            #expect(end == nil)
            #expect(output == Array(bytes.prefix(output.count)), "Cut at \(count)")
        }
    }

    @Test func refusesOtherSizes() {
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes())
        let stream = Zlib.compress(Self.text)
        for count in [0, 1, Self.text.count - 1, Self.text.count + 1] { #expect(Self.decode(&inflater, stream, expecting: count).end == nil) }
    }

    /// Damage: what one thread makes of it, or nothing. Never other bytes.
    @Test func damageNeverPassesForMore() {
        var rng = SplitMix64(seed: 9)
        let bytes = Array(Self.rows.prefix(200_000)), stream = Zlib.compress(bytes)
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes()), serial = DeflateDecoder()
        for _ in 0..<300 {
            var damaged = stream
            damaged[Int.random(in: 0..<stream.count, using: &rng)] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
            serial.reset()
            var expected = [UInt8](repeating: 0, count: bytes.count + 1000)
            let count: Int? = expected.withUnsafeMutableBytes { buffer in
                var span = OutputRawSpan(buffer: buffer, initializedCount: 0)
                guard (try? serial.decompressAll(damaged.span.bytes, into: &span)) != nil else { return nil }
                return span.finalize(for: buffer)
            }
            let (end, output) = Self.decode(&inflater, damaged, expecting: bytes.count)
            #expect((end != nil) == (count == bytes.count))
            if end != nil { #expect(output == Array(expected.prefix(bytes.count))) }
        }
    }

    @Test func stopsWhenItsUserDoes() {
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes())
        let stream = Zlib.compress(Self.text)
        for calls in 1...4 {
            var count = 0
            let end = inflater.decompress(stream.span.bytes, expecting: Self.text.count) { bytes in
                count += 1
                return count == calls ? nil : bytes.byteCount
            }
            #expect(end == nil && count == calls)
        }
    }

    // MARK: Hostile streams

    /// Stored blocks full of whole streams: every window's search finds a real block, and none of them is one of the stream's.
    @Test func passesOverBlocksThatArentOnes() {
        let inner = Zlib.compress(Array(Self.text.prefix(200_000)))
        let bytes = inner + inner + inner
        let stream = Zlib.compress(bytes, level: 0)
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes())
        let (end, output) = Self.decode(&inflater, stream, expecting: bytes.count)
        #expect(end != nil && output == bytes)
    }

    /// Headers whose last code alone is wrong, one after the other: each takes a while to refuse. Nobody waits for a search through them once it's known where the
    /// window's piece begins.
    @Test func leavesSearchesThatNobodyNeeds() {
        var header: [UInt8] = [], bitCount = 0
        func put(_ value: Int, _ count: Int) {
            for bit in 0..<count {
                if bitCount % 8 == 0 { header.append(0) }
                header[header.count - 1] |= UInt8(value >> bit & 1) << UInt8(bitCount % 8)
                bitCount += 1
            }
        }
        // Dynamic, 286 and 30 codes, 19 code lengths, of which 8 and 9 have a bit each. Then a complete code of 226 with 8 bits and 60 with 9, and 30 distances of 8
        // bits, which are too few.
        put(0b100, 3)
        put(29, 5)
        put(29, 5)
        put(15, 4)
        for length in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15] { put(length == 8 || length == 9 ? 1 : 0, 3) }
        for index in 0..<316 { put(index >= 226 && index < 286 ? 1 : 0, 1) }

        let bytes = Array(repeatElement(header, count: (4 << 20) / header.count).joined())
        let stream = Zlib.compress(bytes, level: 0)
        var inflater = ParallelInflater(lanes: 2)
        let (end, output) = Self.decode(&inflater, stream, expecting: bytes.count)
        #expect(end != nil && output == bytes)
        // (A handful of windows' worth: the other thread begins each just before the first one comes to it.)
        #expect(inflater.candidateCount < stream.count / (128 << 10) * 1024 / 2, "\(inflater.candidateCount)")
    }

    /// A pattern that looks like a block to the cheap checks at every other byte: no window is looked at for longer than it's worth.
    @Test func givesWindowsUp() {
        // At bit 0: not the last, dynamic, 257 and 1 codes, 4 code lengths, of which two are 1 bit long; and then nothing that such a header could go on with.
        let pattern: UInt64 = 0b100 | 1 << 17 | 1 << 20
        let block = (0..<8).map { UInt8(truncatingIfNeeded: pattern >> ($0 * 8)) }
        let bytes = Array(repeatElement(block, count: 40_000).joined())
        let stream = Zlib.compress(bytes, level: 0)
        var inflater = ParallelInflater(lanes: 4, sizes: Self.sizes(window: 8 << 10, candidates: 50))
        let (end, output) = Self.decode(&inflater, stream, expecting: bytes.count)
        #expect(end != nil && output == bytes)
        // (The least isn't known: the first thread may be through before another one has begun.)
        #expect(inflater.candidateCount <= 50 * (stream.count / (8 << 10)))
        // The search does stop at each of them.
        let shares = BlockSearch.shares
        let next = BlockSearch.candidate(in: bytes.span.bytes, from: 1, to: bytes.count * 8, shares.span)
        #expect(next == 64)
    }
}

@Suite struct MatchNotesTests {
    /// Literals right after a match stay, for every length and distance that the copies treat differently.
    @Test func endsAreExact() {
        var rng = SplitMix64(seed: 1)
        for distance in Array(1...40) + [255, 32768] {
            var bytes = (0..<32768).map { _ in UInt8.random(in: 0...255, using: &rng) }
            var expected = bytes
            var notes: [(offset: Int, length: Int)] = []
            for length in Array(3...70) + [257, 258] {
                notes.append((expected.count, length))
                for _ in 0..<length {
                    expected.append(expected[expected.count - distance])
                    bytes.append(0xAA)
                }
                // One literal or none.
                if length % 3 != 0 {
                    let literal = UInt8.random(in: 0...255, using: &rng)
                    expected.append(literal)
                    bytes.append(literal)
                }
            }
            let slack = [UInt8](repeating: 0x55, count: 16)
            bytes += slack
            let room = UnsafeMutablePointer<UInt64>.allocate(capacity: notes.count)
            defer { room.deallocate() }
            var taken = MatchNotes(base: room, capacity: notes.count)
            for note in notes { taken.append(at: note.offset, length: note.length, distance: distance) }
            #expect(taken.room == 0)
            var span = bytes.mutableSpan
            var output = span.mutableBytes
            let patterns = MatchNotes.patterns
            taken.replay(in: &output, patterns.span)
            #expect(bytes == expected + slack, "Distance \(distance)")
        }
    }
}

@Suite struct BlockSearchTests {
    /// What the definition says, looked at bit by bit.
    static func isCandidate(_ bytes: [UInt8], _ position: Int) -> Bool {
        func bits(_ offset: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(bytes[(position + offset + $1) / 8] >> ((position + offset + $1) % 8) & 1) << $1 }
        }
        guard bits(0, 3) == 0b100, bits(3, 5) <= 29, bits(8, 5) <= 29 else { return false }
        return (0..<(bits(13, 4) + 4)).reduce(0) { sum, index in
            let length = bits(17 + index * 3, 3)
            return sum + (length == 0 ? 0 : 128 >> length)
        } == 128
    }

    @Test func findsWhatThereIs() {
        var rng = SplitMix64(seed: 2)
        let bytes = (0..<20_000).map { _ in UInt8.random(in: 0...255, using: &rng) }
        let end = (bytes.count - 16) * 8
        let expected = (0..<end).filter { Self.isCandidate(bytes, $0) }
        let shares = BlockSearch.shares
        func next(_ start: Int, _ end: Int) -> Int? { BlockSearch.candidate(in: bytes.span.bytes, from: start, to: end, shares.span) }
        var found: [Int] = [], position = 0
        while let place = next(position, .max) {
            found.append(place)
            position = place + 1
        }
        #expect(found == expected && found.count > 50)
        // An end before one, at it, and after it.
        for candidate in expected.prefix(50) {
            #expect(next(candidate, candidate) == nil)
            #expect(next(candidate, candidate + 1) == candidate)
        }
    }
}
