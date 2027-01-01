public import BytesAsync
public import BytesCompression

// Choosing a compressed stream's source: in parallel where its units decode independently and fit the budget, in
// order (`StreamBlockSource`) otherwise.

extension ParallelStreamSource {
    /// The bytes a decoder may take when the client gives no budget: as NativeAEA's default, 1 GiB.
    static var defaultBudget: Int { 1 << 30 }

    /// The largest unit decoded into a slot: larger `.zst` frames decode in order.
    static var maximumUnitSize: Int { 128 << 20 }

    /// The same for `.xz` blocks and lzip members, whose sizes are all known: what `xz -9` makes (three times its dictionary of 64 MiB). With less, all of what it packed
    /// would decode on one core.
    static var maximumIndexedUnitSize: Int { 192 << 20 }

    /// The most lzip members walked from the end: more decode in order (`plzip`'s default 16 MiB members, 1 TiB).
    static var maximumLzipMembers: Int { 1 << 16 }

    /// Slots beyond one per decoder: how far decoding may run ahead of the unit being handed out.
    static var extraSlots: Int { 2 }

    /// LZ4: the decoded bytes a run of a frame's blocks reaches before another starts: 512 KiB (128 KiB for tests'
    /// small units), or one block where blocks are larger.
    static func lz4UnitTarget(blockMaximum: Int, smallUnits: Bool) -> Int {
        max(blockMaximum, smallUnits ? 128 << 10 : 512 << 10)
    }

    /// LZ4: whether a block (`blockBound` decoded bytes at most, `blockBytes` with its header and checksum) starts a new
    /// run after one of `bound` and `bytes`: when either would pass the target. A run then decodes to at most the target,
    /// and its bytes are at most a block's past it (a stored block's 8 bytes of header and checksum are counted, so runs
    /// of tiny stored blocks stay within a read buffer).
    static func lz4ClosesUnit(bound: Int, bytes: Int, blockBound: Int, blockBytes: Int, target: Int) -> Bool {
        bound + blockBound > target || bytes + blockBytes > target
    }

    /// LZ4: the most the block whose header word is `value` decodes to (``LZ4FrameBlocks/decodedBound(header:blockMaximum:)``),
    /// a compressed one also at most what the frame's stated content size leaves after its stored bytes so far
    /// (`storedBefore`; compressed blocks may decode to nothing). A run bounded so groups small blocks into runs of
    /// their real size; one decoding past it overflows its slot (``BytesError/mismatch``: past the stated size).
    static func lz4BlockBound(header value: UInt32, frame: LZ4FrameDescriptor, storedBefore: Int) -> Int {
        let bound = LZ4FrameBlocks.decodedBound(header: value, blockMaximum: frame.blockMaximum)
        guard value & 0x8000_0000 == 0, let contentSize = frame.contentSize else { return bound }
        return min(bound, max(0, contentSize - storedBefore))
    }

    /// A source for the compressed stream `file` of the stage's input: a ``ParallelStreamSource`` when its units decode
    /// independently (a multi-block `.xz` file, a `.zst` file of several frames, a `.bz2` file of 1 MiB or more,
    /// an `.lz` file of several members, an `.lz4` file of independent blocks, two runs or more) and at least two
    /// decoders fit the budget; a ``ParallelInflateSource`` for DEFLATE of 512 KB or more that the stage maps, whose blocks
    /// several tasks look for; for an `.lz4` file of 512 KB or more with content checksums that isn't such a one (of
    /// linked blocks, `lz4`'s default from 1.12), one that decodes in order with its reading and hashing on tasks beside it;
    /// a ``StreamBlockSource`` otherwise. All hand out the same blocks with the same contract, from pools sized
    /// the same way (the `.lz4` one's buffers have 64 KiB more, for what the next block may refer to, so a tight budget holds fewer).
    ///
    /// Reads a little of the stream through the stage first: an `.xz` file's indexes (from its end), a `.zst` file's
    /// first two frames' headers and block headers, a `.bz2` file's header, an `.lz` file's members' trailers and headers
    /// (from its end), an `.lz4` file's first frame's header and block headers. Anything irregular (an index that doesn't
    /// check out, a frame that doesn't walk, a read that fails) chooses the source decoding in order, which then reports
    /// it as it always has.
    ///
    /// - Parameters:
    ///   - stage: Reads the compressed stream (``BlockReadingStage/read(at:into:)``) from its input.
    ///   - format: The stream's format (`DecompressionFormat(detecting:)`'s, or a container's).
    ///   - file: The compressed stream's bytes in the stage's input.
    ///   - blockSize: The decoded bytes per block (the walkers' segment size).
    ///   - decoders: Decoder tasks at most (the processors to use).
    ///   - expectedSize: What the stream may decode to, if a container says so: a guess (DEFLATE's input is cut by it).
    ///   - extraBuffers: How far decoding may run ahead of the consumer, in blocks.
    ///   - heldBuffers: What the consumer's side holds beyond decoding (writers' references).
    ///   - consumerBuffers: What the consumer holds while it waits for its next block.
    ///   - carryCapacity: The room before each block for what the consumer carries into it.
    ///   - system: The system `decoders` was chosen for (`SystemResources.decoders(decodingAt:into:)`), or `nil` for a
    ///     count someone asked for: a chosen one also comes down for an LZ4 stream with content checksums, which only
    ///     this knows, to as many as the checksums, taken in order, keep busy.
    ///   - budget: Bytes for the pool and the decoders' slots, read buffers, and state, or `nil` for 1 GiB: decoders
    ///     come down to fit (to the source decoding in order, below two).
    public static func make(
        stage: Stage, format: DecompressionFormat, file: Range<Int>, blockSize: Int, decoders: Int, chosenFor system: SystemResources? = nil,
        expectedSize: Int? = nil, extraBuffers: Int, heldBuffers: Int = 0, consumerBuffers: Int = 1, carryCapacity: Int = 0, budget: Int? = nil
    ) -> any StreamingBlockSource<Stage.Failure> {
        if let source = makeParallel(
            stage: stage, format: format, file: file, blockSize: blockSize, decoders: decoders, chosenFor: system, expectedSize: expectedSize, extraBuffers: extraBuffers,
            heldBuffers: heldBuffers, consumerBuffers: consumerBuffers, carryCapacity: carryCapacity, budget: budget
        ) {
            return source
        }
        if case .lz4Frame = format, let source = HashedLZ4Source(
            stage: stage, file: file, blockSize: blockSize, decoders: decoders, extraBuffers: extraBuffers, heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, carryCapacity: carryCapacity, budget: budget
        ) {
            return source
        }
        return StreamBlockSource(
            stage: stage, format: format, file: file, blockSize: blockSize, extraBuffers: extraBuffers, heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, carryCapacity: carryCapacity, budget: budget
        )
    }

    /// ``make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)``'s source if several tasks
    /// can decode the stream, or `nil`: for a client with a cheaper way to decode it in order.
    public static func makeParallel(
        stage: Stage, format: DecompressionFormat, file: Range<Int>, blockSize: Int, decoders: Int, chosenFor system: SystemResources? = nil,
        expectedSize: Int? = nil, extraBuffers: Int, heldBuffers: Int = 0, consumerBuffers: Int = 1, carryCapacity: Int = 0, budget: Int? = nil
    ) -> any StreamingBlockSource<Stage.Failure>? {
        if case let .deflate(container) = format {
            return ParallelInflateSource.make(
                stage: stage, format: container, file: file, blockSize: blockSize, decoders: decoders, chosenFor: system, expectedSize: expectedSize,
                extraBuffers: extraBuffers, heldBuffers: heldBuffers, consumerBuffers: consumerBuffers, carryCapacity: carryCapacity, budget: budget
            )
        }
        return parallel(
            stage: stage, format: format, file: file, blockSize: blockSize, decoders: decoders, chosenFor: system, extraBuffers: extraBuffers,
            heldBuffers: heldBuffers, consumerBuffers: consumerBuffers, carryCapacity: carryCapacity, budget: budget
        )
    }

    /// ``make(stage:format:file:blockSize:decoders:chosenFor:expectedSize:extraBuffers:heldBuffers:consumerBuffers:carryCapacity:budget:)``'s
    /// parallel source, or `nil` where it chooses the one decoding in order; with `smallUnits`, also for streams it
    /// leaves in order only because they're small (`.bz2` files under 1 MiB, `.xz` blocks and lzip members under 64 KiB):
    /// for tests.
    package static func parallel(
        stage: Stage, format: DecompressionFormat, file: Range<Int>, blockSize: Int, decoders: Int, chosenFor system: SystemResources? = nil,
        extraBuffers: Int, heldBuffers: Int = 0, consumerBuffers: Int = 1, carryCapacity: Int = 0, budget: Int? = nil, smallUnits: Bool = false
    ) -> ParallelStreamSource? {
        guard decoders >= 2, !file.isEmpty, let shape = shape(of: stage, format: format, file: file, decoders: decoders, smallUnits: smallUnits) else {
            return nil
        }
        let sizing = BlockBufferPool.sizing(
            blockCapacity: blockSize, carryCapacity: carryCapacity, decoders: 1, extraBuffers: extraBuffers, heldBuffers: heldBuffers,
            consumerBuffers: consumerBuffers, budget: budget
        )
        let room = (budget ?? defaultBudget) - sizing.byteCount
        // (A stream that's mapped is read where it is: no read buffers. Unsafe: only whether it is.)
        let reads = unsafe mappedInput(stage: stage, file: file) == nil
        let perDecoder = shape.slotCapacity + (reads ? shape.readCapacity : 0) + shape.stateSize
        // Two at least: one would decode in order, where the checksum waits for the decoding.
        let useful = if let system, case .lz4(_, contentChecksums: true) = shape.plan { max(2, system.contentChecksumDecoders) } else { Int.max }
        // (No slots beyond the decoders' when every unit has its own: nothing comes after them.)
        let isCounted = switch shape.plan { case .xz, .lzip: true; default: false }
        let needed = min(decoders, useful, shape.units), hasAll = isCounted && needed == shape.units && needed <= max(0, room) / perDecoder
        let count = hasAll ? needed : min(needed, max(0, room - extraSlots * shape.slotCapacity) / perDecoder)
        guard count >= 2 else { return nil }
        return ParallelStreamSource(
            stage: stage, file: file, plan: shape.plan, sizing: sizing, blockSize: blockSize, decoders: count, slotCount: hasAll ? count : count + extraSlots,
            slotCapacity: shape.slotCapacity, readCapacity: shape.readCapacity
        )
    }

    /// What the stream's units are, if it has independent ones: the plan, how many (exactly, or `Int.max` while
    /// unknown: decoders are clamped only by an exact count, as a lower bound would cost throughput), and the memory
    /// each decoder takes.
    struct Shape {
        var plan: Plan
        var units: Int
        var slotCapacity: Int
        var readCapacity: Int
        /// A decoder's own state: its codec's tables and workspace.
        var stateSize: Int
    }

    static func shape(of stage: Stage, format: DecompressionFormat, file: Range<Int>, decoders: Int, smallUnits: Bool) -> Shape? {
        // The stream's mapping, if the stage maps its input: the analysis copies from it, no reads.
        let mapped = unsafe mappedInput(stage: stage, file: file)
        // Reads for the analysis (a few, or a few thousand 3-byte block headers for Zstandard): an array reused, sized
        // by its capacity (re-made for each size it was 4 mallocs per stream).
        let read: (Int, Int, inout [UInt8]) -> Bool = { offset, count, buffer in
            guard offset >= 0, count >= 0, count <= file.count - offset else { return false }
            if buffer.count != count {
                buffer.removeAll(keepingCapacity: true)
                buffer.append(contentsOf: repeatElement(0, count: count))
            }
            return buffer.withUnsafeMutableBytes { raw in
                if let mapped = unsafe mapped {
                    // Unsafe: `count` bytes of the mapping from `offset` (within the stream: checked above), into the
                    // array's `count` bytes, both valid for the closure.
                    unsafe raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: mapped[offset..<(offset + count)]))
                    return true
                }
                do throws(Stage.Failure) {
                    // Unsafe: the array's `count` bytes, valid for the closure.
                    try unsafe stage.read(at: file.lowerBound + offset, into: raw)
                    return true
                } catch {
                    return false
                }
            }
        }
        switch format {
        case .xz:
            guard let blocks = XZBlockIndex.locate(fileSize: file.count, read: read), blocks.count >= 2 else { return nil }
            var largest = 0, stored = 0, total = 0
            for block in blocks {
                // Each block refused past the unit size before it's added: the sum then can't overflow (a forged index
                // claiming sizes near `Int.max / 4` in several streams trapped here).
                guard block.uncompressedSize <= maximumIndexedUnitSize else { return nil }
                largest = max(largest, block.uncompressedSize)
                stored = max(stored, block.storedSize)
                total += block.uncompressedSize
            }
            // Small blocks cost more in handing them round than they gain.
            guard smallUnits || total / blocks.count >= 64 << 10 else { return nil }
            return Shape(plan: .xz(blocks), units: blocks.count, slotCapacity: max(largest, 1), readCapacity: stored + 64, stateSize: 64 << 10)
        case .lzip:
            // Members walked from the end (a read each: at most `maximumLzipMembers`, so a file of 36-byte members can't
            // make the walk long), with xz blocks' limits: each at most a unit, on average at least 64 KiB.
            guard let members = LzipMemberIndex.locate(fileSize: file.count, maximumMembers: maximumLzipMembers, read: read), members.count >= 2 else {
                return nil
            }
            var largest = 0, stored = 0, total = 0
            for member in members {
                // Refused past the unit size before it's added: the sum can't overflow.
                guard member.dataSize <= maximumIndexedUnitSize else { return nil }
                largest = max(largest, member.dataSize)
                stored = max(stored, member.memberSize)
                total += member.dataSize
            }
            guard smallUnits || total / members.count >= 64 << 10 else { return nil }
            return Shape(plan: .lzip(members), units: members.count, slotCapacity: max(largest, 1), readCapacity: stored + 64, stateSize: 64 << 10)
        case let .zstd(maximumWindowSize, sizeHint):
            guard let frames = ZstdFrameIndex.locate(
                fileSize: file.count, maximumFrameSize: maximumUnitSize, maximumWindowSize: maximumWindowSize, stoppingAfter: 2, read: read
            ), frames.count >= 2 else { return nil }
            // Room for frames up to twice the first ones' size (larger ones decode in order, through one decoder);
            // compressed frames at most a little larger than what they decode to. (Sizing from every frame would walk
            // the whole file, a read per block, before decoding starts; files of frames are mostly one size.)
            let largest = max(frames[0].decodedBound, frames[1].decodedBound)
            let slot = min(maximumUnitSize, max(1 << 20, (largest * 2 + 0xFFFF) & ~0xFFFF))
            // The frames counted, in a mapping: walking its headers costs no reads, so a stream of fewer frames than
            // decoders starts only as many (each one not started was a task, its codec, and its waits). A frame the walk
            // can't read leaves the count unknown, as do reads: walking a file's every block header before decoding
            // starts is what sizing from the first frames avoids.
            var units = Int.max
            if unsafe mapped != nil,
               let counted = ZstdFrameIndex.locate(
                   fileSize: file.count, maximumFrameSize: .max, maximumWindowSize: maximumWindowSize, stoppingAfter: decoders, read: read
               ),
               counted.count < decoders {
                // Fewer frames than the limit: the walk reached the end, every frame a job (those too large for a slot
                // too, which the emitter decodes).
                units = counted.count
            }
            return Shape(
                plan: .zstd(maximumWindowSize: maximumWindowSize, sizeHint: sizeHint), units: units, slotCapacity: slot,
                readCapacity: slot + slot / 64 + (64 << 10), stateSize: 1 << 20
            )
        case .bzip2:
            var header: [UInt8] = []
            // A file large enough for several blocks, starting with a stream's header.
            guard smallUnits || file.count >= 1 << 20, read(0, min(4, file.count), &header), header.count == 4, header[0] == 0x42, header[1] == 0x5A, header[2] == 0x68, header[3] >= 0x31,
                  header[3] <= 0x39
            else { return nil }
            // Slots for most blocks' bytes as handed out (a `-9` block's 900,000 bytes, a few times over through runs).
            return Shape(plan: .bzip2, units: .max, slotCapacity: 4 << 20, readCapacity: bzip2Reach, stateSize: 8 << 20)
        case .lz4Frame:
            // The first frame: independent blocks and no dictionary. Then the units the producer would queue, counted by
            // walking the headers as it does: at least two (or the stream decodes in order), and, when the stage maps
            // its input (no reads), up to the decoders, so a stream of fewer units starts only as many.
            var bytes: [UInt8] = []
            guard read(0, min(LZ4FrameDescriptor.maximumSize, file.count), &bytes), bytes.count >= 4,
                  UInt32(littleEndian: bytes.span.bytes.load(fromByteOffset: 0, as: UInt32.self)) == LZ4FrameDescriptor.magic,
                  let first = try? LZ4FrameDescriptor(parsing: bytes.span.bytes), first.independentBlocks, !first.hasDictionary
            else { return nil }
            let target = lz4UnitTarget(blockMaximum: first.blockMaximum, smallUnits: smallUnits)
            let limit = unsafe mapped != nil ? max(2, decoders) : 2
            var units = 0
            var exact = false
            var position = 0
            func word(_ offset: Int, _ bytes: inout [UInt8]) -> UInt32? {
                guard read(offset, 4, &bytes) else { return nil }
                return UInt32(littleEndian: bytes.span.bytes.load(fromByteOffset: 0, as: UInt32.self))
            }
            frames: while units < limit {
                if position == file.count {
                    exact = true
                    break
                }
                // Bytes that aren't a frame's or a skippable frame's magic (a legacy frame, trailing bytes) aren't
                // counted: the producer decodes the rest in order from there.
                guard let magic = word(position, &bytes) else { break }
                if magic & 0xFFFF_FFF0 == LZ4FrameDescriptor.skippableMagic {
                    guard let size = word(position + 4, &bytes), Int(size) <= file.count - position - 8 else { break }
                    position += 8 + Int(size)
                    continue
                }
                guard magic == LZ4FrameDescriptor.magic, read(position, min(LZ4FrameDescriptor.maximumSize, file.count - position), &bytes),
                      let frame = try? LZ4FrameDescriptor(parsing: bytes.span.bytes), !frame.hasDictionary
                else { break }
                let runs = frame.independentBlocks && frame.contentChecksum == first.contentChecksum && frame.blockMaximum <= target
                let checksumSize = frame.blockChecksums ? 4 : 0
                var offset = position + frame.size
                var run = (bound: 0, bytes: 0)
                var stored = 0
                while true {
                    guard let value = word(offset, &bytes) else { break frames }
                    offset += 4
                    if value == 0 {
                        if frame.contentChecksum {
                            guard file.count - offset >= 4 else { break frames }
                            offset += 4
                        }
                        break
                    }
                    let size = Int(value & 0x7FFF_FFFF)
                    let blockBytes = 4 + size + checksumSize
                    guard size <= frame.blockMaximum, blockBytes - 4 <= file.count - offset else { break frames }
                    if runs {
                        let blockBound = lz4BlockBound(header: value, frame: frame, storedBefore: stored)
                        if value & 0x8000_0000 != 0 { stored += size }
                        if run.bytes > 0, lz4ClosesUnit(bound: run.bound, bytes: run.bytes, blockBound: blockBound, blockBytes: blockBytes, target: target) {
                            units += 1
                            run = (0, 0)
                        }
                        run.bound += blockBound
                        run.bytes += blockBytes
                    }
                    offset += blockBytes - 4
                }
                // The frame's last run (or its only unit, decoded in order).
                units += 1
                position = offset
            }
            guard units >= 2 else { return nil }
            // Slots for a run and the decoder's slack; read buffers for a run's bytes (at most a block's past the target:
            // ``lz4ClosesUnit``) and its frame's end mark and checksum. No codec: blocks decode from their bytes alone.
            return Shape(
                plan: .lz4(unitTarget: target, contentChecksums: first.contentChecksum), units: exact ? units : .max,
                slotCapacity: target + LZ4FrameBlocks.slack, readCapacity: target + 64, stateSize: 4 << 10
            )
        default:
            return nil
        }
    }

    /// The stream's bytes, if the stage maps its input.
    @unsafe
    static func mappedInput(stage: Stage, file: Range<Int>) -> UnsafeRawBufferPointer? {
        // Unsafe: the stage's mapping of the stream, valid while the engine's tasks run (its rule).
        unsafe stage.storedBytes(of: BlockJob(index: 0, rawOffset: 0, rawSize: file.count, storedSize: file.count, fileOffset: file.lowerBound))
    }
}
