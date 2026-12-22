import Bytes
import BytesAsync
import BytesCompression
import BytesCompressionAsync
import BytesTesting
import BytesTestSupport
import Synchronization
import Testing

/// `.lz4` files decoded in parallel: runs of each frame's independent blocks decoded by the decoders, frames of linked
/// blocks (and anything that doesn't walk) decoded in order by the emitter, content checksums hashed as blocks are
/// queued, against `StreamBlockSource` decoding the same files (`lz4`'s, from Homebrew).
extension ParallelStreamSourceTests {
    static let lz4Available = ReferenceTools.lz4 != nil

    /// `lz4 OPTIONS` of `data`, or nothing without the tool (the tests needing it are disabled then).
    static func lz4(_ data: [UInt8], _ options: [String] = []) -> [UInt8] {
        (try? ReferenceTools.lz4Frame(data, options)) ?? []
    }

    /// Frames of `text` in every shape the walk meets, with what they decode to: each option set's frame of a piece of
    /// the text, a skippable frame and an empty frame between them.
    static let lz4Options: [[String]] = [
        ["-B4"], ["-B4", "-BX"], ["-B4", "--no-frame-crc"], ["-B4", "--content-size"], ["-B5", "-BX", "--content-size"],
        ["-B4", "--no-frame-crc", "-BX"], ["-B4", "-BD"], ["-B6"],
    ]

    static let lz4Concatenated: (stream: [UInt8], expected: [UInt8]) = {
        let text = Self.text
        var stream: [UInt8] = []
        var start = 0
        for (index, options) in lz4Options.enumerated() {
            let size = [150_000, 70001, 200_000, 0, 333_333, 40000, 120_000, 286_666][index]
            stream += lz4(Array(text[start..<(start + size)]), options)
            if index == 1 { stream += skippable(77) }
            if index == 4 { stream += lz4([], ["-B4"]) }
            start += size
        }
        return (stream, Array(text[..<start]))
    }()

    /// A stream of incompressible bytes (stored blocks) between compressible ones.
    static let lz4Stored: (stream: [UInt8], expected: [UInt8]) = {
        let data = Array(Self.text[..<300_000]) + SampleBytes.random(400_000, seed: 7) + Array(Self.text[300_000..<500_000])
        return (lz4(data, ["-B4", "-BX"]), data)
    }()

    /// Where each block header of the stream's first frame is (its end mark last).
    static func lz4BlockHeaders(_ stream: [UInt8]) throws -> [Int] {
        let header = try LZ4FrameDescriptor(parsing: stream.span.bytes)
        var offsets: [Int] = []
        var offset = header.size
        while true {
            offsets.append(offset)
            let value = Int(stream[offset]) | Int(stream[offset + 1]) << 8 | Int(stream[offset + 2]) << 16 | Int(stream[offset + 3]) << 24
            if value == 0 { return offsets }
            offset += 4 + (value & 0x7FFF_FFFF) + (header.blockChecksums ? 4 : 0)
        }
    }

    /// Every option set and the concatenation, read and mapped, at block sizes that do and don't divide the runs: the
    /// stream's bytes in full blocks but the last, all the input counted; only frames of linked blocks decoded in order.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"), arguments: [4096, 65536, 300_000])
    func lz4DecodesLikeTheStream(blockSize: Int) async {
        var cases = Self.lz4Options.map { options in (options.joined(separator: " "), Self.lz4(Self.text, options), Self.text, options.contains("-BD") ? 1 : 0) }
        // Frames of linked blocks, without a content checksum among frames with one, or of blocks larger than a run
        // (the first frame's 128 KiB here) decode in order: five.
        cases.append(("concatenated", Self.lz4Concatenated.stream, Self.lz4Concatenated.expected, 5))
        cases.append(("stored blocks", Self.lz4Stored.stream, Self.lz4Stored.expected, 0))
        for (name, stream, expected, inOrder) in cases {
            for mapped in [false, true] {
                guard let source = Self.parallel(stream, .lz4Frame, blockSize: blockSize, mapped: mapped) else {
                    // A frame of linked blocks alone isn't decoded in parallel.
                    #expect(name.contains("-BD"), "\(name)")
                    continue
                }
                let result = await Self.drained(source)
                #expect(result.failure == nil, "\(name): \(String(describing: result.failure))")
                #expect(result.bytes == expected, "\(name), mapped: \(mapped)")
                #expect(result.sizes.dropLast().allSatisfy { $0 == blockSize }, "\(name)")
                #expect(source.consumedInput.load(ordering: .relaxed) == stream.count, "\(name)")
                #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == inOrder, "\(name)")
            }
        }
    }

    /// The factory: independent blocks in parallel; linked blocks, the legacy frame, a dictionary, and a stream of one
    /// run in order.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4Chooses() {
        func make(_ stream: [UInt8], decoders: Int = 4) -> any StreamingBlockSource<TestFailure> {
            ParallelStreamSource.make(stage: Self.stage(stream), format: .lz4Frame, file: 0..<stream.count, blockSize: 65536, decoders: decoders, extraBuffers: 2)
        }
        let text = Self.text
        #expect(make(Self.lz4(text, ["-B4"])) is ParallelStreamSource<MemoryStage>)
        #expect(make(Self.lz4(text, ["-B4"]), decoders: 1) is StreamBlockSource<MemoryStage>)
        #expect(make(Self.lz4(text, ["-B4", "-BD"])) is StreamBlockSource<MemoryStage>)
        #expect(make(Self.lz4(text, ["-l"])) is StreamBlockSource<MemoryStage>)
        // One 4 MiB block: one run.
        #expect(make(Self.lz4(text, ["-B7"])) is StreamBlockSource<MemoryStage>)
        // Under one run of 64 KiB blocks.
        #expect(make(Self.lz4(Array(text[..<300_000]), ["-B4"])) is StreamBlockSource<MemoryStage>)
        var dictionary = Self.lz4(text, ["-B4"])
        dictionary[4] |= 1 // A dictionary ID's flag: the header's checksum no longer matches either.
        #expect(make(dictionary) is StreamBlockSource<MemoryStage>)
    }

    /// Frames that aren't what their headers say, and damaged checksums: both sources fail (the parallel one with a
    /// prefix handed out), with the same kind of failure.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4DamagedFrames() async throws {
        let text = Self.text
        // A content size one too large and one too small (the header's checksum byte made to match).
        let sized = Self.lz4(text, ["-B4", "--content-size"])
        for change in [1, -1] {
            var stream = sized
            let size = UInt64(text.count + change)
            for byte in 0..<8 { stream[6 + byte] = UInt8(truncatingIfNeeded: size >> (8 * UInt64(byte))) }
            stream[14] = UInt8(truncatingIfNeeded: XXHash32.hash(stream.span.bytes.extracting(4..<14)) >> 8)
            await Self.lz4Agree(stream, expecting: .mismatch, "content size \(change)")
        }
        // The content checksum.
        var stream = Self.lz4(text, ["-B4"])
        stream[stream.count - 2] ^= 0x10
        await Self.lz4Agree(stream, expecting: .checksumMismatch, "content checksum")
        // A block's checksum, in the third block.
        let checked = Self.lz4(text, ["-B4", "-BX"])
        let headers = try Self.lz4BlockHeaders(checked)
        stream = checked
        stream[headers[3] - 2] ^= 0x01
        await Self.lz4Agree(stream, expecting: .checksumMismatch, "block checksum")
        // A block header claiming more than the frame's largest block, after runs of the frame were queued.
        stream = Self.lz4(text, ["-B4"])
        let blocks = try Self.lz4BlockHeaders(stream)
        let claimed = (64 << 10) + 1
        for byte in 0..<4 { stream[blocks[6] + byte] = UInt8(truncatingIfNeeded: claimed >> (8 * byte)) }
        await Self.lz4Agree(stream, expecting: .invalidValue, "block past the largest")
        // The content checksum of a frame ending exactly where a block ends, followed by another frame.
        let exact = Self.lz4(Array(text[..<(4 * 65536)]), ["-B4"]) + Self.lz4(Array(text[(4 * 65536)...]), ["-B4"])
        var damaged = exact
        let firstEnd = Self.lz4(Array(text[..<(4 * 65536)]), ["-B4"]).count
        damaged[firstEnd - 1] ^= 0x80
        await Self.lz4Agree(damaged, expecting: .checksumMismatch, blockSize: 65536, "frame ending at a block's end")
        let source = try #require(Self.parallel(exact, .lz4Frame, blockSize: 65536))
        #expect(await Self.drained(source).bytes == text)
    }

    /// Both sources fail on `stream`, the parallel one with `error` (decoding in order may name another of the same
    /// damage) and a prefix of the text handed out.
    ///
    /// With two faults, the error can differ (documented, `lz4TwoFaults`): a frame whose content checksum is wrong,
    /// ending inside a pool block, then a following frame whose first unit fails. Decoding in order reports the
    /// checksum; the parallel source reports the later unit's failure, which the frontier reaches before the hash
    /// reaches the frame's end (the block it ends in isn't full). Both hand out a prefix of the stream's bytes, the
    /// first frame's unverified.
    static func lz4Agree(_ stream: [UInt8], expecting error: BytesError, blockSize: Int = 4096, _ name: String) async {
        await agree(stream, .lz4Frame, whole: text, blockSize: blockSize, name)
        guard let source = parallel(stream, .lz4Frame, blockSize: blockSize) else {
            Issue.record("\(name): not parallel")
            return
        }
        let result = await drained(source)
        guard case let .engine(.decoding(found, _, kind)) = result.failure else {
            Issue.record("\(name): \(String(describing: result.failure))")
            return
        }
        #expect(found == error && kind == .stream, "\(name): \(found)")
    }

    /// Two faults: a frame with a wrong content checksum ending inside a pool block, then a frame whose fourth block
    /// header claims more than the largest block (or whose first block is corrupt). Both sources fail, each with a
    /// prefix of the text handed out; decoding in order names the checksum, the parallel source the later unit's
    /// failure where the frontier reaches it before the hash reaches the first frame's end (documented: `lz4Agree`).
    /// Pins the errors as they are.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4TwoFaults() async throws {
        let text = Self.text
        var first = Self.lz4(Array(text[..<100_000]), ["-B4"])
        first[first.count - 2] ^= 0x10
        var pastLargest = Self.lz4(Array(text[100_000..<400_000]), ["-B4"])
        let headers = try Self.lz4BlockHeaders(pastLargest)
        for byte in 0..<4 { pastLargest[headers[3] + byte] = UInt8(truncatingIfNeeded: ((64 << 10) + 1) >> (8 * byte)) }
        var corrupt = Self.lz4(Array(text[100_000..<400_000]), ["-B4"])
        let corruptHeaders = try Self.lz4BlockHeaders(corrupt)
        for index in (corruptHeaders[0] + 4)..<(corruptHeaders[0] + 40) { corrupt[index] = 0xFF }
        for (name, stream) in [("past the largest", first + pastLargest), ("corrupt block", first + corrupt)] {
            for blockSize in [4096, 1000, 65536] {
                let reference = await Self.drained(Self.serial(stream, .lz4Frame, blockSize: blockSize))
                let result = try await Self.drained(#require(Self.parallel(stream, .lz4Frame, blockSize: blockSize)))
                guard case let .engine(.decoding(serialError, _, _)) = reference.failure,
                      case let .engine(.decoding(parallelError, _, _)) = result.failure
                else {
                    Issue.record("\(name) \(blockSize): \(String(describing: reference.failure)), \(String(describing: result.failure))")
                    continue
                }
                #expect(text.starts(with: result.bytes) && text.starts(with: reference.bytes), "\(name) \(blockSize)")
                #expect(serialError == .checksumMismatch, "\(name) \(blockSize)")
                // The checksum, where the first frame's last block fills before the frontier reaches the failure:
                // the frame ends at a block's end (1,000), or the second frame's first runs fill that block (the bad
                // header comes after them). Otherwise the corrupt block's failure.
                let checksumFirst = name == "past the largest" || blockSize == 1000
                #expect(parallelError == (checksumFirst ? .checksumMismatch : .invalidValue), "\(name) \(blockSize): \(parallelError)")
            }
        }
    }

    /// Cut short at places through the concatenation (inside headers, blocks, checksums, and frames decoded in order):
    /// both sources fail, or both decode.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4CutStreams() async {
        let (stream, expected) = Self.lz4Concatenated
        for step in 1..<16 {
            let cut = stream.count * step / 16 + step
            await Self.agree(Array(stream.prefix(cut)), .lz4Frame, whole: expected, "cut at \(cut)")
        }
    }

    /// The fewest buffers and a trickling consumer, runs straddling blocks everywhere: as for Zstandard frames (a
    /// copier's last write counted before it waits), with the content hash taken with the push token.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"), .ownThreads(timeLimit: .minutes(1)), arguments: [2, 3, 6])
    func lz4TrickledConsumerWithTheFewestBuffers(decoders: Int) async throws {
        let (stream, expected) = Self.lz4Concatenated
        for blockSize in [1000, 9999] {
            let source = try #require(Self.parallel(stream, .lz4Frame, blockSize: blockSize, decoders: decoders, extraBuffers: 0))
            let result = await Self.drained(source, yieldsPerBlock: 4)
            #expect(result.failure == nil && result.bytes == expected, "\(decoders) decoders, \(blockSize): \(String(describing: result.failure))")
        }
    }

    /// Cancelling after each of the first blocks: the cancellation failure, every buffer and slot back.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"), .ownThreads(timeLimit: .minutes(1)), arguments: [2, 8])
    func lz4CancellingMidStream(decoders: Int) async throws {
        let (stream, _) = Self.lz4Concatenated
        for stopAfter in [0, 1, 5, 40] {
            let source = try #require(Self.parallel(stream, .lz4Frame, blockSize: 3000, decoders: decoders, extraBuffers: 0))
            let failure: TestFailure? = await Task(executorPreference: OwnThreads.executor) {
                await source.withDecoding { _ in
                    do throws(TestFailure) {
                        var taken = 0
                        if stopAfter == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                        while let block = try await source.nextBlock() {
                            _ = consume block
                            taken += 1
                            if taken == stopAfter { withUnsafeCurrentTask { $0?.cancel() } }
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
            }.value
            #expect(failure == .engine(.cancelled), "\(decoders) decoders, after \(stopAfter)")
            #expect(source.pool.buffersInUse == 0)
            #expect(source.slotsInUse == 0)
        }
    }

    // MARK: Frames built block by block

    static func le32(_ value: Int) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// One block (its size word and bytes) of `chunk`, from `lz4 -B4 --no-frame-crc`.
    static func lz4Block(_ chunk: [UInt8]) -> [UInt8] {
        let frame = lz4(chunk, ["-B4", "--no-frame-crc"])
        return Array(frame[7..<(frame.count - 4)]) // The 7-byte header, the block, the end mark.
    }

    /// A frame of `blocks` (size words and bytes; block checksums appended if asked) of largest block `sizeCode`, with
    /// `content`'s checksum (damaged if asked) and its stated size if asked.
    static func lz4Frame(
        _ blocks: [[UInt8]], content: [UInt8], sizeCode: UInt8 = 4, blockChecksums: Bool = false, contentChecksum: Bool = true,
        statesSize: Bool = false, damageContent: Bool = false
    ) -> [UInt8] {
        var flags: UInt8 = 0x60 // Version 1, independent blocks.
        if blockChecksums { flags |= 0x10 }
        if statesSize { flags |= 0x08 }
        if contentChecksum { flags |= 0x04 }
        var descriptor: [UInt8] = [flags, sizeCode << 4]
        if statesSize { descriptor += le32(content.count) + [0, 0, 0, 0] }
        var frame: [UInt8] = [0x04, 0x22, 0x4D, 0x18] + descriptor + [UInt8(truncatingIfNeeded: XXHash32.hash(descriptor.span.bytes) >> 8)]
        for block in blocks {
            frame += block
            if blockChecksums { frame += le32(Int(XXHash32.hash(block.span.bytes.extracting(4...)))) }
        }
        frame += [0, 0, 0, 0]
        if contentChecksum { frame += le32(Int(XXHash32.hash(content.span.bytes) ^ (damageContent ? 1 : 0))) }
        return frame
    }

    /// The compressed block of `size` bytes that decodes to the most (one literal, then a match of offset 1 as long as
    /// the rest of the block's bytes can say), and what it decodes to.
    static func lz4WorstBlock(_ size: Int) -> (block: [UInt8], decoded: [UInt8]) {
        var block: [UInt8]
        var match: Int
        switch size {
        case 0: return ([0, 0, 0, 0], [])
        case 1..<4:
            block = [UInt8((size - 1) << 4)] + [UInt8](repeating: 0x61, count: size - 1)
            match = 0
        case 4:
            block = [0x1E, 0x61, 1, 0]
            match = 18
        default:
            block = [0x1F, 0x61, 1, 0] + [UInt8](repeating: 255, count: size - 5) + [254]
            match = 4 + 15 + 255 * (size - 5) + 254
        }
        let decoded = [UInt8](repeating: 0x61, count: (size >= 4 ? 1 : size - 1) + match)
        return (le32(size) + block, decoded)
    }

    /// The most a compressed block decodes to, exactly: the worst block of each size decodes to it, through the decoder
    /// the runs use and the streaming one, and a frame of worst blocks between ordinary ones decodes in parallel.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4WorstCaseBlocks() async throws {
        for size in [1, 2, 3, 4, 5, 6, 7, 100, 1000, 1031] {
            let (block, decoded) = Self.lz4WorstBlock(size)
            #expect(decoded.count == LZ4FrameBlocks.maximumDecodedSize(compressedSize: size), "\(size)")
            var output = [UInt8](repeating: 0, count: 300_000)
            let count = try output.withUnsafeMutableBytes { out in
                try block.withUnsafeBytes { try unsafe LZ4FrameBlocks.decodeIndependent($0, blockMaximum: 256 << 10, blockChecksums: false, into: out) }
            }
            #expect(Array(output[..<count]) == decoded, "\(size)")
        }
        // Ordinary 64 KiB blocks of text, then worst blocks of 1,000 and 1,031 bytes (254,000 and 261,904 bytes, under
        // the 256 KiB the frame allows), and so on: content size stated or not.
        let text = Self.text
        var blocks: [[UInt8]] = []
        var content: [UInt8] = []
        for index in 0..<6 {
            let chunk = Array(text[(index * 65536)..<((index + 1) * 65536)])
            blocks.append(Self.lz4Block(chunk))
            content += chunk
            let worst = Self.lz4WorstBlock(index.isMultiple(of: 2) ? 1000 : 1031)
            blocks.append(worst.block)
            content += worst.decoded
        }
        for statesSize in [false, true] {
            let stream = Self.lz4Frame(blocks, content: content, sizeCode: 5, statesSize: statesSize)
            let reference = await Self.drained(Self.serial(stream, .lz4Frame))
            #expect(reference.failure == nil && reference.bytes == content, "\(String(describing: reference.failure))")
            for blockSize in [4096, 65536] {
                let source = try #require(Self.parallel(stream, .lz4Frame, blockSize: blockSize))
                let result = await Self.drained(source)
                #expect(result.failure == nil && result.bytes == content, "\(statesSize) \(blockSize): \(String(describing: result.failure))")
            }
        }
        // A stated size the blocks decode past (each block's bound clamped by it): a mismatch, as in order.
        var lying = Self.lz4Frame(blocks, content: content, sizeCode: 5, statesSize: true)
        for (byte, value) in Self.le32(content.count - 300_000).enumerated() { lying[6 + byte] = value }
        lying[14] = UInt8(truncatingIfNeeded: XXHash32.hash(lying.span.bytes.extracting(4..<14)) >> 8)
        await Self.agree(lying, .lz4Frame, whole: content, "stated size too small")
        let failed = try await Self.drained(#require(Self.parallel(lying, .lz4Frame)))
        guard case let .engine(.decoding(error, _, _)) = failed.failure else {
            Issue.record("\(String(describing: failed.failure))")
            return
        }
        #expect(error == .mismatch)
    }

    /// `frame` (`lz4`'s) with its header's largest block made `sizeCode`'s (its checksum byte to match).
    static func lz4Restated(_ frame: [UInt8], sizeCode: UInt8) -> [UInt8] {
        var frame = frame
        let end = 6 + (frame[4] & 0x08 != 0 ? 8 : 0)
        frame[5] = sizeCode << 4
        frame[end] = UInt8(truncatingIfNeeded: XXHash32.hash(frame.span.bytes.extracting(4..<end)) >> 8)
        return frame
    }

    /// Whether `lz4` takes `-B` as a size in bytes: before 1.11 it writes 64 KiB blocks whatever it's given.
    static let lz4TakesBlockSizes = (try? lz4BlockHeaders(lz4([UInt8](repeating: 0, count: 4096), ["-B1024"])).count).map { $0 > 2 } ?? false

    /// Small blocks in a frame allowing large ones (a streaming writer's flushes): runs by what each block can decode to
    /// (255 times its bytes, less 1,001), not one block a run by the frame's largest.
    @Test(.enabled(if: lz4TakesBlockSizes, "needs lz4 1.11 or later (-B in bytes)"))
    func lz4SmallBlocksGroup() async throws {
        let text = Self.text
        for options in [["-B1024"], ["-B1024", "--content-size", "-BX"]] {
            // 1 KiB blocks in a frame of 4 MiB blocks: 1,172 blocks, which were 1,172 units.
            let stream = Self.lz4Restated(Self.lz4(text, options), sizeCode: 7)
            let blocks = try Self.lz4BlockHeaders(stream).count - 1
            let source = try #require(Self.parallel(stream, .lz4Frame, decoders: 8))
            let result = await Self.drained(source)
            #expect(result.failure == nil && result.bytes == text, "\(options): \(String(describing: result.failure))")
            let units = source.unitsProduced.load(ordering: .relaxed)
            #expect(units > 1 && units * 8 < blocks, "\(options): \(units) units of \(blocks) blocks")
        }
    }

    /// Stored blocks of no bytes, frames of no bytes between others (their checksums compared at once, nothing
    /// recorded), and a damaged one: as in order.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4EmptyBlocksAndFrames() async throws {
        let text = Self.text
        var blocks: [[UInt8]] = []
        for index in 0..<6 {
            blocks.append(Self.lz4Block(Array(text[(index * 65536)..<((index + 1) * 65536)])))
            blocks.append([0, 0, 0, 0x80])
        }
        let content = Array(text[..<(6 * 65536)])
        let empty = Self.lz4Frame([], content: [])
        let emptyCompressed = Self.lz4Frame([[1, 0, 0, 0, 0]], content: [])
        let damaged = Self.lz4Frame([], content: [], damageContent: true)
        for checks in [false, true] {
            let frame = Self.lz4Frame(blocks, content: content, blockChecksums: checks)
            let stream = frame + empty + emptyCompressed + frame + empty
            for blockSize in [65536, 1000] {
                let result = try await Self.drained(#require(Self.parallel(stream, .lz4Frame, blockSize: blockSize)))
                #expect(result.failure == nil && result.bytes == content + content, "\(checks) \(blockSize): \(String(describing: result.failure))")
                await Self.lz4Agree(frame + empty + damaged + frame, expecting: .checksumMismatch, blockSize: blockSize, "damaged empty frame")
            }
        }
        // Thousands of frames of no bytes: nothing recorded for the hash; a frame of bytes after them still checked.
        let many = Self.lz4Frame(blocks, content: content) + Array([[UInt8]](repeating: empty, count: 5000).joined()) + Self.lz4Frame(blocks, content: content)
        let result = try await Self.drained(#require(Self.parallel(many, .lz4Frame)))
        #expect(result.failure == nil && result.bytes == content + content)
    }

    /// Thousands of tiny frames past the checks the hash may lag behind: the rest in order, decoded and checked.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4ManyTinyFrames() async throws {
        let text = Self.text
        let content = Array(text[..<(6 * 65536)])
        let blocks = (0..<6).map { Self.lz4Block(Array(text[($0 * 65536)..<(($0 + 1) * 65536)])) }
        var stream = Self.lz4Frame(blocks, content: content)
        var expected = content
        for index in 0..<3000 {
            let byte = [text[index]]
            stream += Self.lz4Frame([[2, 0, 0, 0, 0x10] + byte], content: byte) // A block of one literal.
            expected += byte
        }
        stream += Self.lz4Frame(blocks, content: content)
        expected += content
        for maximum in [16, 1 << 16] {
            for blockSize in [65536, 4096] {
                let source = try #require(Self.parallel(stream, .lz4Frame, blockSize: blockSize))
                source.maximumPendingChecks = maximum
                let result = await Self.drained(source)
                #expect(result.failure == nil && result.bytes == expected, "\(maximum) \(blockSize): \(String(describing: result.failure))")
                // Past the cap, one unit in order: the rest.
                #expect(source.unitsDecodedInOrder.load(ordering: .relaxed) == (maximum == 16 ? 1 : 0), "\(maximum) \(blockSize)")
            }
        }
        // A damaged tiny frame's checksum, before and after the cap.
        for damage in [10, 2900] {
            var damaged = Self.lz4Frame(blocks, content: content)
            for index in 0..<3000 {
                let byte = [text[index]]
                damaged += Self.lz4Frame([[2, 0, 0, 0, 0x10] + byte], content: byte, damageContent: index == damage)
            }
            let source = try #require(Self.parallel(damaged, .lz4Frame))
            source.maximumPendingChecks = 16
            let result = await Self.drained(source)
            #expect(result.failure != nil && expected.starts(with: result.bytes), "damaged at \(damage)")
        }
    }

    /// Bytes after the last frame: counted as a unit (the stream parallel) only if they start a frame or a skippable
    /// frame; as in order either way.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"))
    func lz4TrailingBytes() async {
        let text = Self.text
        let one = Self.lz4(Array(text[..<100_000]), ["-B4"]) // Under a run.
        let two = one + Self.lz4(Array(text[100_000..<200_000]), ["-B4"])
        let trailers: [([UInt8], Bool)] = [
            ([0], false), ([0, 0, 0], false), ([UInt8](repeating: 0, count: 16), false), ([0x02, 0x21, 0x4C, 0x18], false),
            (Self.skippable(10), false), (Self.lz4([], ["-B4"]), true), (Self.lz4(Array(text[..<1000]), ["-B4"]), true),
        ]
        for (trailing, parallel) in trailers {
            #expect((Self.parallel(one + trailing, .lz4Frame) != nil) == parallel, "\(trailing.count) after one run")
            #expect(Self.parallel(two + trailing, .lz4Frame) != nil)
            await Self.agree(two + trailing, .lz4Frame, whole: Array(text[..<200_000]) + Array(text[..<1000]), "\(trailing.count) after two")
        }
    }

    /// Mapped input: decoders up to the units the walk counts (to the end, under the decoders), as for Zstandard.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"), .ownThreads(timeLimit: .minutes(1)))
    func lz4MappedRunsCountTheDecoders() async throws {
        let text = Self.text
        let stream = Self.lz4(Array(text[..<300_000]), ["-B4"]) + Self.lz4(Array(text[300_000..<400_000]), ["-B4"])
        // 128 KiB runs: 3 in the first frame, 1 in the second.
        for (decoders, mapped, count) in [(8, true, 4), (8, false, 8), (3, true, 3), (2, true, 2)] {
            let source = try #require(Self.parallel(stream, .lz4Frame, decoders: decoders, mapped: mapped))
            #expect(source.decoderCount == count, "\(decoders), mapped \(mapped)")
            let result = await Self.drained(source)
            #expect(result.failure == nil && result.bytes == Array(text[..<400_000]), "\(decoders), mapped \(mapped)")
            // Read or mapped, a decoder per run: read, the count is unknown up front, but decoders start per unit.
            #expect(source.decodersStarted.load(ordering: .relaxed) == min(decoders, 4), "\(decoders), mapped \(mapped)")
        }
        let cut = try #require(Self.parallel(Array(stream.dropLast(5)), .lz4Frame, decoders: 8, mapped: true))
        #expect(cut.decoderCount == 8)
    }

    /// A count chosen for a machine comes down to what the content checksums, hashed in order, keep busy, and only for
    /// frames that have them; a count someone asked for stands.
    @Test(.enabled(if: lz4Available, "lz4 isn't installed"), .ownThreads(timeLimit: .minutes(1)))
    func lz4ContentChecksumsLimitChosenDecoders() async throws {
        let system = SystemResources(coreLevels: [.init(.performance, count: 24, clusterCores: 6), .init(.efficiency, count: 8)], memory: 256 << 30)
        let one = SystemResources(coreLevels: [.init(.performance, count: 1)], memory: 1 << 30)
        let text = Self.text
        for (options, chosen, count) in [
            (["-B4"], system, 6), (["-B4", "--no-frame-crc"], system, 32), (["-B4"], nil, 32), (["-B4"], one, 2),
        ] as [([String], SystemResources?, Int)] {
            let stream = Self.lz4(text, options)
            let source = try #require(ParallelStreamSource.parallel(
                stage: Self.stage(stream), format: .lz4Frame, file: 0..<stream.count, blockSize: 65536, decoders: 32, chosenFor: chosen,
                extraBuffers: 2, smallUnits: true
            ))
            #expect(source.decoderCount == count, "\(options)")
            let result = await Self.drained(source)
            #expect(result.failure == nil && result.bytes == text, "\(options)")
        }
    }
}

/// `.lz4` cut at every byte of a stream of small frames (the header walk ending at every offset, read and mapped).
@Suite(.bulk) struct ParallelStreamSourceLZ4BulkTests {
    @Test(.enabled(if: ParallelStreamSourceTests.lz4Available, "lz4 isn't installed"))
    func everyCut() async {
        let text = Array(ParallelStreamSourceTests.text[..<6000])
        var stream: [UInt8] = []
        for (index, options) in [["-B4"], ["-B4", "-BX"], ["-B4", "--content-size"], ["-B4", "-BD"], ["-B4"]].enumerated() {
            stream += ParallelStreamSourceTests.lz4(Array(text[(index * 1200)..<((index + 1) * 1200)]), options)
        }
        for cut in 0...stream.count {
            await ParallelStreamSourceTests.agree(Array(stream.prefix(cut)), .lz4Frame, whole: text, blockSize: 512, "cut at \(cut)")
        }
    }
}
