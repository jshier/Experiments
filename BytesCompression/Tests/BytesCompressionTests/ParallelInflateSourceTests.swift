//
//  ParallelInflateSourceTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesReferenceCodecs
import BytesTesting
import BytesTestSupport
import Dispatch
import Synchronization
import Testing

/// One DEFLATE stream decoded by several tasks gives what `StreamBlockSource` gives: the same bytes in full blocks, the same errors.
@Suite struct ParallelInflateSourceTests {
    typealias Source = ParallelInflateSource<MemoryStage>
    typealias Drained = ParallelStreamSourceTests.Drained

    static let formats: [DeflateFormat] = [.gzip, .zlib, .raw]

    /// `raw` in a container.
    static func wrap(_ raw: [UInt8], of bytes: [UInt8], _ format: DeflateFormat) -> [UInt8] {
        func bytesOf(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        return switch format {
        case .raw: raw
        case .zlib: [0x78, 0x9C] + raw + bytesOf(Adler32.checksum(bytes.span.bytes)).reversed()
        case .gzip: [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3] + raw + bytesOf(CRC32.checksum(bytes.span.bytes)) + bytesOf(UInt32(truncatingIfNeeded: bytes.count))
        }
    }

    static func gzip(_ bytes: [UInt8]) -> [UInt8] { wrap(Zlib.compress(bytes), of: bytes, .gzip) }

    static func source(
        _ stream: [UInt8], _ format: DeflateFormat, lanes: Int = 4, blockSize: Int = 50_000, sizes: ParallelInflater.Sizes = ParallelInflaterTests.sizes(), extraBuffers: Int = 2
    ) throws -> Source {
        let system = SystemResources(coreLevels: [.init(.performance, count: 32)], memory: 64 << 30)
        return try #require(Source.make(
            stage: MemoryStage(bytes: stream, blocks: [], mapped: true), format: format, file: 0..<stream.count, blockSize: blockSize, decoders: lanes, chosenFor: system,
            extraBuffers: extraBuffers, sizes: sizes
        ))
    }

    static func serially(_ stream: [UInt8], _ format: DeflateFormat, blockSize: Int = 50_000) async -> Drained {
        await ParallelStreamSourceTests.drained(StreamBlockSource(
            stage: MemoryStage(bytes: stream, blocks: []), format: .deflate(format), file: 0..<stream.count, blockSize: blockSize, extraBuffers: 2
        ))
    }

    /// Without the block's number, which may differ (`ParallelInflateSource`, "Whatever is wrong").
    static func error(_ failure: TestFailure?) -> BytesError? {
        guard case let .engine(.decoding(error, _, .stream)) = failure else { return nil }
        return error
    }

    /// Decodes with both, and compares.
    static func compare(_ stream: [UInt8], _ format: DeflateFormat, of bytes: [UInt8], lanes: Int = 4, blockSize: Int = 50_000, _ label: String) async throws {
        let source = try source(stream, format, lanes: lanes, blockSize: blockSize)
        let result = await ParallelStreamSourceTests.drained(source)
        let expected = await serially(stream, format, blockSize: blockSize)
        #expect((result.failure == nil) == (expected.failure == nil), "\(label): \(String(describing: result.failure)), not \(String(describing: expected.failure))")
        #expect(error(result.failure) == error(expected.failure), "\(label)")
        // (Of a stream that fails either may hand out more: up to a chunk of the decompressor's.)
        #expect(result.bytes.count > expected.bytes.count - (1 << 20) && result.bytes == Array(bytes.prefix(result.bytes.count)), "\(label)")
        #expect(result.sizes.dropLast().allSatisfy { $0 == blockSize }, "\(label)")
        if expected.failure == nil {
            #expect(result.bytes == expected.bytes && result.sizes == expected.sizes, "\(label)")
            #expect(source.consumedInput.load(ordering: .relaxed) == stream.count, "\(label)")
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: [(3, 50_000), (8, 4096), (5, 1 << 20)])
    func decodesWhatOneTaskDoes(lanes: Int, blockSize: Int) async throws {
        for (name, bytes) in ParallelInflaterTests.samples {
            for (index, (encoding, encode)) in ParallelInflaterTests.encodings.enumerated() {
                let format = Self.formats[index % 3]
                try await Self.compare(Self.wrap(encode(bytes), of: bytes, format), format, of: bytes, lanes: lanes, blockSize: blockSize, "\(name), \(encoding), \(format)")
            }
        }
    }

    /// Lanes decode ahead: with one task, or one after the other, the test above would pass.
    @Test(.ownThreads(timeLimit: .minutes(1))) func decodesAhead() async throws {
        let rows = ParallelInflaterTests.rows
        let source = try Self.source(Self.wrap(Zlib.compress(rows, level: 1), of: rows, .gzip), .gzip, sizes: ParallelInflaterTests.sizes(window: 16 << 10, output: 1 << 20, notes: 100_000))
        // Whoever decodes a piece whose history is known, after the first, goes no further before another has decoded one without.
        let isAhead = DispatchSemaphore(value: 0), known = Atomic(0)
        source.onPiece = { hasUnknownHistory in
            if hasUnknownHistory {
                isAhead.signal()
            } else if known.add(1, ordering: .relaxed).newValue == 2 {
                #expect(isAhead.wait(timeout: .now() + 20) == .success, "Nobody decodes ahead")
            }
        }
        let result = await ParallelStreamSourceTests.drained(source)
        #expect(result.failure == nil && result.bytes == rows)
        #expect(source.lanesStarted.load(ordering: .relaxed) == 4)
        #expect(source.piecesAhead.load(ordering: .relaxed) > 0)
    }

    /// The fewest buffers there can be, blocks smaller and larger than pieces, a slow consumer.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [1000, 65_536, 2 << 20])
    func needsNoMoreBuffers(blockSize: Int) async throws {
        let rows = ParallelInflaterTests.rows
        for yields in [0, 20] {
            let source = try Self.source(Self.gzip(rows), .gzip, lanes: 6, blockSize: blockSize, extraBuffers: 0)
            let result = await ParallelStreamSourceTests.drained(source, yieldsPerBlock: yields)
            #expect(result.failure == nil && result.bytes == rows)
            // Damaged at the end: the rest is decoded with the block that's half full.
            var damaged = Self.gzip(rows)
            damaged[damaged.count - 1] ^= 1
            let failed = try await ParallelStreamSourceTests.drained(Self.source(damaged, .gzip, lanes: 6, blockSize: blockSize, extraBuffers: 0), yieldsPerBlock: yields)
            #expect(Self.error(failed.failure) == .mismatch)
        }
    }

    // MARK: Members

    @Test(.ownThreads(timeLimit: .minutes(2))) func readsMembers() async throws {
        let rows = ParallelInflaterTests.rows, text = ParallelInflaterTests.text
        let small = Array(text.prefix(1000)), none = Self.gzip([])
        let zeros = [UInt8](repeating: 0, count: 5000)
        for (name, stream, bytes) in [
            ("two", Self.gzip(rows) + Self.gzip(text), rows + text),
            ("small ones after", Self.gzip(rows) + Self.gzip(small) + none + Self.gzip(small), rows + small + small),
            ("small ones before", none + Self.gzip(small) + Self.gzip(rows), small + rows),
            ("zeros after", Self.gzip(rows) + zeros, rows),
            ("one zero after", Self.gzip(rows) + [0], rows),
            ("zeros, then not", Self.gzip(rows) + zeros + [1], rows),
            ("garbage after", Self.gzip(rows) + small, rows),
            ("a byte after", Self.gzip(rows) + [0x1F], rows),
            ("a header after", Self.gzip(rows) + none.prefix(10), rows),
            ("only zeros", zeros, []),
            ("garbage", small, []),
        ] {
            try await Self.compare(stream, .gzip, of: bytes, name)
        }
        // Wrong checksums and sizes, in each of three.
        let parts = [Self.gzip(text), Self.gzip(rows), Self.gzip(text)]
        for part in 0..<3 {
            for byte in [8, 4] {
                var parts = parts
                parts[part][parts[part].count - byte] ^= 1
                try await Self.compare(Array(parts.joined()), .gzip, of: text + rows + text, "Member \(part), byte \(byte)")
            }
        }
    }

    /// Members are looked at once each, however many there are, and only large ones by several.
    @Test(.ownThreads(timeLimit: .minutes(1))) func leavesSmallMembersToOneTask() async throws {
        let none = Self.gzip([])
        let many = Array(repeatElement(none, count: 60_000).joined())
        let source = try Self.source(many, .gzip)
        let result = await ParallelStreamSourceTests.drained(source)
        #expect(result.failure == nil && result.bytes.isEmpty)
        #expect(source.membersInPieces.load(ordering: .relaxed) == 1)

        // Two of 600 KB, compressed, whose sizes are worth it.
        var rng = SplitMix64(seed: 3)
        let large = (0..<1_000_000).map { _ in UInt8.random(in: 0..<28, using: &rng) }
        let two = try Self.source(Self.gzip(large) + Self.gzip(large), .gzip)
        let both = await ParallelStreamSourceTests.drained(two)
        #expect(both.failure == nil && both.bytes == large + large)
        #expect(two.membersInPieces.load(ordering: .relaxed) == 2)
    }

    // MARK: What isn't right

    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: formats) func reportsCutStreams(format: DeflateFormat) async throws {
        let bytes = Array(ParallelInflaterTests.rows.prefix(200_000)), stream = Self.wrap(Zlib.compress(bytes), of: bytes, format)
        for count in Array(1..<40) + Array(stride(from: 40, to: stream.count - 20, by: stream.count / 40)) + Array((stream.count - 20)..<stream.count) {
            try await Self.compare(Array(stream.prefix(count)), format, of: bytes, blockSize: 10_000, "\(format) cut at \(count)")
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(2)), arguments: formats) func reportsDamage(format: DeflateFormat) async throws {
        var rng = SplitMix64(seed: 11)
        let bytes = Array(ParallelInflaterTests.rows.prefix(200_000)), stream = Self.wrap(Zlib.compress(bytes), of: bytes, format)
        for _ in 0..<100 {
            var damaged = stream
            let place = Int.random(in: 0..<stream.count, using: &rng)
            damaged[place] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
            // (Other bytes may come out before anything is wrong: the serial source's.)
            let result = try await ParallelStreamSourceTests.drained(Self.source(damaged, format, blockSize: 10_000))
            let expected = await Self.serially(damaged, format, blockSize: 10_000)
            #expect((result.failure == nil) == (expected.failure == nil) && Self.error(result.failure) == Self.error(expected.failure), "\(format), byte \(place)")
            #expect(result.bytes.starts(with: expected.bytes), "\(format), byte \(place)")
            if expected.failure == nil { #expect(result.bytes == expected.bytes, "\(format), byte \(place)") }
        }
    }

    /// What was handed out isn't the stream's, as with a file that changed meanwhile: decoding it again must not end well.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [DeflateFormat.gzip, .zlib]) func neverContinuesOtherBytes(format: DeflateFormat) async throws {
        let rows = ParallelInflaterTests.rows
        let stream = Self.wrap(Zlib.compress(rows), of: rows, format)
        // (Its trailer isn't what was handed out, and then decoding it again finds nothing wrong with it.)
        let source = try Self.source(stream, format)
        source.checksumMask = 1
        let result = await ParallelStreamSourceTests.drained(source)
        #expect(Self.error(result.failure) == .checksumMismatch)
    }

    // MARK: Stopping

    /// Its consumer leaves after every number of blocks.
    @Test(.ownThreads(timeLimit: .minutes(1))) func stopsAnywhere() async throws {
        let rows = ParallelInflaterTests.rows, stream = Self.gzip(rows)
        for count in 0...8 {
            for extraBuffers in [0, 2] {
                let source = try Self.source(stream, .gzip, lanes: 8, extraBuffers: extraBuffers)
                await source.withDecoding { _ in
                    for _ in 0..<count {
                        let size = try? await source.nextBlock()?.rawSize
                        #expect(size == 50_000)
                    }
                }
                #expect(source.pool.buffersInUse == 0)
            }
        }
    }

    /// Stopped by whoever hands out a piece, with the others at work or waiting; and while it's decoded again.
    @Test(.ownThreads(timeLimit: .minutes(1)), arguments: [0, 1, 3, 6]) func stopsBetweenPieces(piece: Int) async throws {
        let rows = ParallelInflaterTests.rows
        for isDamaged in [false, true] {
            var stream = Self.gzip(rows)
            if isDamaged { stream[stream.count - 1] ^= 1 }
            let source = try Self.source(stream, .gzip, lanes: 8)
            source.beforePiece = { [weak source] in if $0 == piece { source?.stop(.consumer) } }
            let result = await ParallelStreamSourceTests.drained(source)
            #expect(result.failure == .consumer)
            #expect(result.bytes == Array(rows.prefix(result.bytes.count)))
        }
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func stopsBeforeItBegins() async throws {
        let source = try Self.source(Self.gzip(ParallelInflaterTests.rows), .gzip)
        source.stop(.consumer)
        let result = await ParallelStreamSourceTests.drained(source)
        #expect(result.failure == .consumer && result.bytes.isEmpty)
    }

    @Test(.ownThreads(timeLimit: .minutes(1))) func endsWhenItsTaskIsCancelled() async throws {
        let rows = ParallelInflaterTests.rows
        for count in [0, 1, 4] {
            let source = try Self.source(Self.gzip(rows), .gzip)
            let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
                await source.withDecoding { _ in
                    do throws(TestFailure) {
                        if count == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                        var taken = 0
                        while let block = try await source.nextBlock() {
                            _ = consume block
                            taken += 1
                            if taken == count { withUnsafeCurrentTask { $0?.cancel() } }
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
            }.value
            #expect(failure == .engine(.cancelled))
            #expect(source.pool.buffersInUse == 0)
        }
    }

    // MARK: Choosing

    /// As many lanes as the machine keeps busy, whatever machine it is.
    @Test func lanesFollowTheMachine() {
        func lanes(_ levels: [SystemResources.CoreLevel]) -> Int { Source.lanes(on: SystemResources(coreLevels: levels, memory: 16 << 30)) }
        let ofM3Ultra = lanes([.init(.performance, count: 24), .init(.efficiency, count: 8)])
        #expect(ofM3Ultra == 5)
        #expect(lanes([.init(.performance, count: 8), .init(.efficiency, count: 2)]) == ofM3Ultra)
        // An M1: its efficiency cores make up for the one that's missing.
        #expect(lanes([.init(.performance, count: 4), .init(.efficiency, count: 4)]) == 6)
        #expect(lanes([.init(.performance, count: 2)]) == 2)
        #expect(lanes([.init(.performance, count: 1)]) == 1)
    }

    @Test func choosesOneTaskWhereSeveralDontHelp() throws {
        let stream = [UInt8](repeating: 0x55, count: 1 << 20)
        func make(_ count: Int = 1 << 20, mapped: Bool = true, decoders: Int = 8, cores: Int = 8, budget: Int? = nil) -> any StreamingBlockSource<TestFailure> {
            ParallelStreamSource.make(
                stage: MemoryStage(bytes: stream, blocks: [], mapped: mapped), format: .deflate(.gzip), file: 0..<count, blockSize: 1 << 20, decoders: decoders,
                chosenFor: SystemResources(coreLevels: [.init(.performance, count: cores)], memory: 16 << 30), extraBuffers: 30, budget: budget
            )
        }
        let several = try #require(make() as? Source)
        #expect(several.laneCount == 5)
        // Not the thirty blocks that a serial decoder may run ahead.
        #expect(several.pool.count == 4)
        #expect((make(decoders: 4) as? Source)?.laneCount == 4)
        #expect((make(budget: 12 << 20) as? Source)?.laneCount ?? 0 <= 5)
        for one in [make(100_000), make(mapped: false), make(decoders: 2), make(cores: 1), make(cores: 2), make(budget: 5 << 20)] {
            #expect(one is StreamBlockSource<MemoryStage>)
        }
    }
}
