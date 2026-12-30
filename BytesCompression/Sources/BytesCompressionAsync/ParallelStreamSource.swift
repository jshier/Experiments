public import Bytes
import BytesAsync
public import BytesCompression
public import Synchronization

// One compressed stream whose units decode independently (an `.xz` file's blocks, a `.zst` file's frames, a `.bz2`
// file's blocks) decoded by several tasks at once, and handed out exactly as `StreamBlockSource` hands out a stream it
// decodes on one task: in order, in full pool buffers but the last. `ParallelStreamSource.make` chooses between them.
//
// The tasks (one discarding task group in `run()`):
// - A producer (`run()`'s own task) finds the units and queues them in order: an `.xz` file's from its indexes (read
//   when the source is made), a `.zst` file's by walking its frame and block headers, a `.bz2` file's by scanning for
//   the block magic. It starts a decoder for each unit it queues, up to the decoder count (`WorkerStarts`): a stream of
//   fewer units than decoders, or of a count not known up front (read rather than mapped, or bzip2's), starts no
//   decoder it doesn't need.
// - Decoders take a free slot (a buffer the size of the largest unit), then the next unit (in that order, as
//   `ParallelBlockDecoder`'s take a buffer, then a block: the unit the emitter waits for always has a slot), decode it
//   into the slot, and publish it in a ring (unit `i` at `i % slots`: the units taken and not yet copied out are
//   consecutive and hold a slot each, so no two share a place).
// - `.xz` blocks and Zstandard frames are copied out of their slots by the decoders (below); the emitter (a child
//   task) handles only what must happen in order: a unit's failure, a frame it decodes itself, and the end.
// - bzip2's emitter takes the units in order, checks what spans them (its chain of blocks and streams), run-length
//   decodes (or copies) each into pool buffers, and queues the full ones for the consumer, as `StreamBlockSource` does.
//
// Copying in the decoders (`.xz`, Zstandard; one emitter copying everything was the limit: 0.65 of 1.1 ms for 32 MiB
// of 512 KiB frames on 32 decoders). Everything below is under `results`' lock unless it says otherwise.
// - Offsets: a unit's place in the decoded stream is the sum of the sizes before it. `frontier` is the first unit
//   without one; whoever publishes a unit advances it over every published, decoded unit from there (`advance`),
//   moving each from the ring to the `assigned` queue with its offset (its slot goes with it). The frontier stops at a
//   unit not yet published, a failed one, or one the emitter decodes in order (the emitter's: it takes that one out of
//   the ring, and advances the frontier past it when it has its size). Nothing waits for an offset: a decoder whose
//   unit isn't assigned yet moves on to the next.
// - Copies: `assigned` is first in, first out, in unit order. Whoever advanced the frontier copies from it until it's
//   empty (`copyAssigned`); decoders also take from it before each new unit, and the emitter before each wait, so
//   copies run on as many tasks as are free. A copier writes its unit's bytes into the pool buffers of the blocks
//   `offset / blockCapacity...` in increasing order, then releases the slot.
// - Pool buffers are taken in block order (`blockBuffer`): `blocks[b % pool.count]` holds block `b`'s buffer once it's
//   taken and until it's queued for the consumer. Under the lock a copier takes every block up to the one it needs
//   that the pool has free (`tryAcquire`); when the pool has none, one task (`acquiring`) waits in the pool's
//   `acquire()` outside the lock for block `acquiredBlocks`, and the others wait in `blockWaiters` until it's done.
//   Taking buffers in another order could deadlock: later blocks would hold every buffer while an earlier one, which
//   the consumer needs first, waits for one. In block order it can't: whoever waits for block `n` took its unit from
//   the front of `assigned`, so every earlier unit is copied or being copied by a task that has the buffers it needs
//   below `n`; those blocks fill, are queued, and the consumer gives buffers back.
// - Full blocks: each block counts the bytes it still waits for (`remaining`: the block's size, the last block's
//   once the emitter knows the end). The copier that brings one to 0 queues it, if it's the next for the consumer; one
//   task at a time queues (`pushing`, the token), and it looks again under the lock after each block, so a block that
//   fills while another task holds the token is queued by that task: none is lost, and they're queued in order.
//   Queueing never waits: the consumer's queue has room for every buffer of the pool.
// - The emitter waits (one continuation, `wants` saying for what) for the frontier to stop at a unit of its own, the
//   end, or a stop; and, before reporting a failure or ending, for every block before it to be queued
//   (`publishedBlocks`). Whoever changes what it waits for wakes it (`takeEmitterIfReady`) under the same lock.
//
// Memory: the slots, a read buffer and a decoder per task, and the emitter's streaming decoder for Zstandard frames it
// decodes in order (at the first), all made once; nothing per unit or block (the queues and the ring are sized up
// front).

/// A compressed stream decoded in order into a pool's blocks: ``StreamBlockSource`` (one task), or
/// ``ParallelStreamSource`` (independent units decoded at once). `make(stage:format:file:…)`
/// chooses.
public protocol StreamingBlockSource<Failure>: OrderedBlockSource {
    /// Compressed bytes consumed so far, in stream order: a progress fraction of a stream whose decoded size isn't
    /// known.
    var consumedInput: Atomic<Int> { get }
}

extension StreamBlockSource: StreamingBlockSource {}

/// One compressed stream of independent units decoded by several tasks at once, and handed out as
/// ``StreamBlockSource`` hands out a stream: blocks in order, each filled to ``BlockBufferPool/blockCapacity`` but the
/// last, failures in stream order (``BlockDecodingError/decoding(_:block:kind:)`` of kind ``BlockKind/stream``, naming
/// the block being filled), and the same stop, cancellation, and release.
///
/// The units, and how each is found:
/// - **`.xz` blocks**, from the streams' indexes, read from the file's end when the source is made (as `xz --list`
///   does). Each block is decoded on its own: its header, its LZMA2 data, its padding, and its check (CRC-32 or CRC-64)
///   are checked, and its sizes against its index record. What the streaming decoder checks of the streams (headers,
///   footers, indexes, padding) is checked when they're located.
/// - **lzip members**, from their trailers' member sizes, walked from the file's end to its start (one read each:
///   a member's header and the trailer before it). Each member is decoded on its own, its LZMA data ending exactly at
///   its trailer, its CRC-32 and sizes checked. A member that doesn't decode on its own has the rest of the file decoded
///   in order by the emitter, from its start: trailing bytes forged as a trailer can walk to a member that isn't one.
///   Most files with trailing bytes, and files with version 0 members, decode in order.
/// - **Zstandard frames**, by walking their headers and block headers. A frame too large for a slot, and anything
///   that doesn't walk as a frame, is decoded in order by the streaming decoder (which reports what's wrong).
/// - **bzip2 blocks**, by scanning for their 48-bit magic at every bit (it has no index). A match is decoded where it
///   is, and accepted only where the stream's previous block ended exactly (or after its stream's header); the
///   emitter reads the stream headers and end markers itself, and checks each block's CRC (as it undoes its run-length
///   coding) and each stream's combined CRC. Matches inside compressed data are decoded and dropped; past a budget of
///   such waste (a quarter of the file), the rest is decoded in order. Trailing bytes after a stream that don't start
///   another are ignored, as the streaming decoder ignores them.
///
/// A unit's failure is reported when the emitter reaches it, with nothing of the unit handed out (the streaming
/// decoder hands out what it decoded of a block before its check fails).
public final class ParallelStreamSource<Stage: BlockReadingStage>: StreamingBlockSource, @unchecked Sendable {
    // Unchecked: the constants are `Sendable`; the ring, the offsets, the blocks, and the waits are under `results`'
    // lock, the rest atomics, a mutex, and BytesAsync's queues and pools. Slots are written only by the task holding
    // one (a decoder; after it's published, the emitter or a copier reads it); a pool buffer's block bytes only by the
    // copiers of the units it holds, each its own range, until the block is queued.
    public typealias Failure = Stage.Failure

    public let pool: BlockBufferPool
    public var pools: [BlockBufferPool] { [pool] }
    public let counters = BlockDecodingCounters()
    public let consumedInput = Atomic<Int>(0)
    /// Decoder tasks at most: one starts for each unit the producer queues, up to this many.
    package let decoderCount: Int

    /// Decoder tasks started, published once ``run()``'s tasks have ended (for tests: one per unit queued, up to
    /// ``decoderCount``; 0 until then).
    package let decodersStarted = Atomic<Int>(0)
    private let decodersRunning = Atomic<Int>(0)

    /// The index of a decoder now running: 0 for the first, below the decoders' count (no more are started).
    private func takeDecoderIndex() -> Int { decodersRunning.add(1, ordering: .relaxed).oldValue }

    /// Slots held now (for tests: 0 once ``run()`` has returned).
    package var slotsInUse: Int { slotsHeld.load(ordering: .relaxed) }

    /// bzip2: the bytes of false matches decoders may decode (matches of the block magic inside blocks, which a hostile
    /// file can fill with them) before the rest is decoded in order: a quarter of the file, and 8 MiB. Set before
    /// ``run()`` (tests set it to 0).
    package var wasteBudget: Int

    /// LZ4: the frames' content checksums the hash may lag behind before the producer leaves the rest to be decoded in
    /// order (16 bytes each: 1 MiB). Set before ``run()`` (tests set it low).
    package var maximumPendingChecks = 1 << 16

    /// Units the emitter decoded itself, in order: bzip2 blocks past the waste budget (or where no match was decoded),
    /// Zstandard frames too large for a slot (and the rest of a stream the walk couldn't read). 0 for a regular file
    /// (for tests: the scan missed none, the frames fit).
    package let unitsDecodedInOrder = Atomic<Int>(0)

    /// The units the producer queued, once it's done (for tests: LZ4 runs sized by what their blocks decode to).
    package let unitsProduced = Atomic<Int>(0)

    /// Zstandard: streaming decoders the emitter made for the frames it decodes in order (for tests: at most one, made
    /// at the first, whatever the count).
    package let inlineDecodersMade = Atomic<Int>(0)

    /// bzip2: the bytes scanned for matches at a time (tests make it small, so magics straddle its ends).
    package var scanChunk = 4 << 20

    /// Tests' observer (``BlockDecoderEvent``; this source sends only `.published`, once a block is queued for the
    /// consumer): set before ``run()``, never during. It may run under the source's lock: it may resume tasks but must
    /// not call back into the source. `nil` (the default) costs a check per block, nothing per byte.
    package var observer: (@Sendable (BlockDecoderEvent) -> Void)?

    let stage: Stage
    let file: Range<Int>
    let plan: Plan
    /// A slot's bytes: the largest unit the decoders take.
    let slotCapacity: Int
    /// A decoder's read buffer's bytes.
    let readCapacity: Int
    /// Every slot, `slotCapacity` bytes each, in one storage (one storage per slot was 2 mallocs each: 25 a stream),
    /// handed to decoders as they take units.
    ///
    /// Its extra bytes, after the slots, are every decoder's read buffer, `readCapacity` bytes each (decoder `d`'s from
    /// `d * readCapacity`): one storage for both. None when the stage maps its input (nothing is read). Their pages are
    /// touched only by decoders that read.
    let slots: AsyncBufferPool
    /// `.xz`, Zstandard: how many units are assigned and not yet taken by a copier, so a task with nothing to copy skips
    /// the lock (idle copiers taking it to find nothing were most of its contention: 32 decoders finishing together).
    /// Advisory: incremented in ``advance(_:)``'s critical section, decremented after a pop, never below the units left
    /// (relaxed is enough: whoever assigns units copies until none is left, and sees its own increments).
    let assignedHint = Atomic<Int>(0)
    let slotsHeld = Atomic<Int>(0)
    let jobs: StartedJobs<UnitJob>
    let results: Mutex<Results>
    /// `.xz`, lzip, Zstandard, and LZ4 units are copied out of their slots by the decoders; bzip2's by the emitter.
    let copiesInDecoders: Bool
    /// LZ4: frames' sizes checked as the frontier passes their units; and, with `hashesContent`, their content checksums
    /// hashed by whoever queues blocks for the consumer (the push token's holder), outside the lock.
    let framed: Bool
    let hashesContent: Bool
    /// Full blocks for the consumer, in order.
    let queue: AsyncQueue<Published>
    let failure = FirstFailure<Failure>()
    let stopped = Atomic<Bool>(false)
    /// No more units are needed (the emitter is done, decodes the rest itself, or the source is stopped): the producer
    /// and the decoders stop.
    let finished = Atomic<Bool>(false)

    /// The units and how to decode them.
    enum Plan: Sendable {
        case xz([XZBlockLocation])
        case lzip([LzipMemberLocation])
        /// The format's window limit, and its size hint: no frame's window is larger (as decoding in order bounds them).
        case zstd(maximumWindowSize: Int, sizeHint: Int?)
        case bzip2
        /// LZ4 frames' independent blocks in runs of at most `unitTarget` decoded bytes (and as many stored), each frame's
        /// content checksum hashed in order as its blocks are queued for the consumer when the first frame has one
        /// (`contentChecksums`: frames that differ from it decode in order).
        case lz4(unitTarget: Int, contentChecksums: Bool)
    }

    /// A unit to decode.
    struct UnitJob: Sendable {
        var index: Int
        /// Its bytes in the stage's input (bzip2: from the byte its magic starts in).
        var offset: Int
        var count: Int
        /// bzip2: the bit of the first byte its magic starts at.
        var bit = 0
        /// xz: its uncompressed size; lzip: its data size; zstd: the most its frame decodes to.
        var rawSize = 0
        /// xz: its index record's unpadded size, and its stream's check.
        var unpadded = 0
        var check = XZCheck.none
        /// bzip2: the bytes read end at the next match, and can be read to the largest block's size if decoding needs
        /// more (the match was false).
        var extendable = false
        /// zstd, LZ4: decoded by the emitter, streaming (too large for a slot, or not a frame the walk could read; LZ4:
        /// a frame of linked blocks).
        var inline = false
        /// LZ4: the frame's largest block, and whether its blocks carry checksums.
        var blockMaximum = 0
        var blockChecksums = false
        /// LZ4: the frame's first and last units; its stated content size (or -1), and its content checksum (on its last
        /// unit, if the frame has one).
        var frameStart = false
        var frameEnd = false
        var contentSize = -1
        var expected: UInt32?
        /// LZ4: a unit that fails as decoding in order fails there (a block header past its frame's limits or the file's
        /// end, after units of the frame were queued): published with this error, not decoded.
        var failure: BytesError?
    }

    /// A unit decoded (or failed), in a slot.
    struct UnitResult: Sendable {
        var job: UnitJob
        var slot: Int
        /// The bytes in the slot (bzip2: the block's bytes before its run-length coding is undone).
        var produced = 0
        var error: BytesError?
        var readFailure: Failure?
        /// bzip2: the bit after the block, in the stage's input, and its stored CRC.
        var endBit = 0
        var storedCRC: UInt32 = 0
        /// bzip2: whether `produced` bytes are the block's as handed out (or its bytes before its run-length coding is
        /// undone).
        var expanded = false
        /// bzip2: the block's length before its run-length coding is undone (what its stream's level limits).
        var blockLength = 0

        /// `.xz`, Zstandard: decoded into its slot, for a copier to copy out (not a failure, nor the emitter's).
        var isCopyable: Bool { error == nil && readFailure == nil && !job.inline }
    }

    /// `.xz`, Zstandard: a decoded unit's place in the stream, to copy out of its slot.
    struct Assigned {
        var slot: Int
        var offset: Int
        var count: Int
    }

    /// A place in the ring of published units, and one in the queue of units assigned: two rings of the same length in
    /// one array (one each was a malloc more a stream), otherwise unrelated.
    struct RingEntry {
        var assigned = Assigned(slot: -1, offset: 0, count: 0)
        var result: UnitResult?
    }

    /// `.xz`, Zstandard: a block's pool buffer, from when it's taken until it's queued for the consumer.
    struct BlockEntry {
        var buffer = -1
        /// The bytes not yet written: 0 once the block is full.
        var remaining = 0
    }

    /// What the emitter waits for.
    enum Wants {
        case nothing
        /// bzip2: unit `index` published (or the end).
        case unit(Int)
        /// `.xz`, Zstandard: the frontier stopped at a unit of the emitter's, or at the end.
        case frontier
        /// `.xz`, Zstandard: this many blocks queued for the consumer.
        case published(Int)
    }

    /// The ring of published units, the offsets and blocks of the units copied out in the decoders, and the waits,
    /// under one lock.
    struct Results: ~Copyable {
        /// Unit `i` at `i % ring.count` (a slot each).
        var ring: [RingEntry]
        /// The units produced, once the producer has finished; and why it stopped early, if it failed.
        var endIndex = Int.max
        var producerFailure: Failure?
        /// Stopped or finished: publishing releases the slot, and every wait ends.
        var closed = false
        var emitter: Continuation<Void, Never>?
        var wants = Wants.nothing

        // `.xz`, Zstandard (the file's header says who changes what).

        /// The first unit without an offset, and its offset (the bytes of every unit before it).
        var frontier = 0
        var frontierOffset = 0
        /// Units with offsets not yet taken by a copier, in unit order: a ring of `ring.count` (each holds a slot), its
        /// places the entries' `assigned`, from `assignedHead`.
        var assignedHead = 0
        var assignedCount = 0
        /// Block `b`'s entry at `b % blocks.count` (`pool.count`: no more blocks can be taken and not queued).
        var blocks: [BlockEntry]
        /// Blocks with buffers taken (in order), taken for queueing (in order), and queued.
        var acquiredBlocks = 0
        var takenBlocks = 0
        var publishedBlocks = 0
        /// A task waits in the pool for block `acquiredBlocks`'s buffer; the others wait here until it has it.
        var acquiring = false
        var blockWaiters: WaiterQueue<Continuation<Void, Never>>
        /// A task is queueing blocks for the consumer (the token).
        var pushing = false
        /// The decoded stream's size, once the emitter knows it.
        var end = Int.max

        // LZ4 (the file's header, "Content checksums").

        /// Frames' content checksums are hashed (the push token carries the hash).
        let hashes: Bool
        /// The bytes of the frame the frontier is in, before it.
        var frameDecoded = 0
        /// The content hash and how far it reached, here while no task holds the push token (the token's holder has it).
        var hash = ContentHash()
        /// Frames' ends (decoded offsets) not yet reached by the hash, in order, from `checksHead`.
        var checks: [FrameCheck] = []
        var checksHead = 0

        init(count: Int, blocks: Int, waiters: Int, checks: Int) {
            ring = Array(repeating: RingEntry(), count: count)
            self.blocks = Array(repeating: BlockEntry(), count: blocks)
            blockWaiters = WaiterQueue(capacity: waiters)
            emitter = nil
            hashes = checks > 0
            if hashes { self.checks.reserveCapacity(checks) }
        }

        /// The first frame end the hash hasn't reached, if any.
        var nextCheck: FrameCheck? { checksHead < checks.count ? checks[checksHead] : nil }

        mutating func popCheck() {
            checksHead += 1
            // Empty: its storage reused from the start (frames end a few at a time).
            if checksHead == checks.count {
                checks.removeAll(keepingCapacity: true)
                checksHead = 0
            }
        }

        /// Records a frame's end for the hash, the checks already passed dropped once they're half the storage (a hash
        /// always a frame behind never empties it): the storage stays within twice the checks pending.
        mutating func appendCheck(_ check: FrameCheck) {
            if checksHead >= 64, checksHead * 2 >= checks.count {
                checks.removeSubrange(0..<checksHead)
                checksHead = 0
            }
            checks.append(check)
        }

        /// Frames' ends recorded and not yet reached by the hash.
        var pendingChecks: Int { checks.count - checksHead }

        /// Compares the hash with every frame ending where it reached (a frame of no bytes, or one whose end was recorded
        /// while the hash's holder hashed up to it), resetting it after each: `false` at the first that differs. Only
        /// while no task holds the push token.
        mutating func checkReached() -> Bool {
            while let check = nextCheck, check.end <= hash.hashed {
                if let expected = check.expected, hash.state.digest != expected { return false }
                hash.state = XXHash32()
                popCheck()
            }
            return true
        }

        /// bzip2: unit `index` is published, or won't be.
        func isReady(_ index: Int) -> Bool {
            closed || index >= endIndex || ring[index % ring.count].result?.job.index == index
        }

        /// The frontier is at the end, or at a published unit the emitter handles (a failure, or a frame it decodes).
        var frontierStopped: Bool {
            if frontier >= endIndex { return true }
            guard let result = ring[frontier % ring.count].result, result.job.index == frontier else { return false }
            return !result.isCopyable
        }

        /// Whether what the emitter waits for has happened (or the source is stopped).
        func satisfies(_ wants: Wants) -> Bool {
            if closed { return true }
            return switch wants {
            case .nothing: false
            case let .unit(index): isReady(index)
            case .frontier: frontierStopped
            case let .published(count): publishedBlocks >= count
            }
        }

        /// The emitter, if it waits and what it waits for has happened: to resume outside the lock.
        mutating func takeEmitterIfReady() -> Continuation<Void, Never>? {
            guard emitter != nil, satisfies(wants) else { return nil }
            wants = .nothing
            return emitter.take()
        }

        mutating func appendAssigned(_ unit: Assigned) {
            precondition(assignedCount < ring.count, "ParallelStreamSource: more units assigned than slots")
            var position = assignedHead + assignedCount
            if position >= ring.count { position -= ring.count }
            ring[position].assigned = unit
            assignedCount += 1
        }

        mutating func popAssigned() -> Assigned? {
            guard assignedCount > 0 else { return nil }
            let unit = ring[assignedHead].assigned
            assignedHead += 1
            if assignedHead == ring.count { assignedHead = 0 }
            assignedCount -= 1
            return unit
        }

        /// Block `block`'s size: the block capacity, the last block's the rest of the stream once its end is known.
        func size(of block: Int, capacity: Int) -> Int {
            min(capacity, end - block * capacity)
        }

        /// Takes block `takenBlocks` for queueing if it's full and no task holds the token (taking the token, and with it
        /// the content hash where frames are hashed: no lock round of its own).
        mutating func takePushable(capacity: Int) -> Push? {
            guard !pushing, !closed, takenBlocks < acquiredBlocks else { return nil }
            let position = takenBlocks % blocks.count
            guard blocks[position].remaining == 0 else { return nil }
            let block = Published(index: takenBlocks, buffer: blocks[position].buffer, rawOffset: takenBlocks * capacity, rawSize: size(of: takenBlocks, capacity: capacity))
            blocks[position] = BlockEntry()
            takenBlocks += 1
            pushing = true
            return Push(block: block, hasher: hashes ? Hasher(hash: hash, next: nextCheck ?? FrameCheck(end: .max)) : nil)
        }
    }

    /// What the emitter finds for a unit.
    enum Next {
        case result(UnitResult)
        /// Past the last unit (with the producer's failure, if it failed there).
        case end(Failure?)
        case stopped
    }

    /// A full block for the consumer.
    struct Published: Sendable {
        var index: Int
        var buffer: Int
        var rawOffset: Int
        var rawSize: Int
    }

    /// `.xz`, Zstandard: where the frontier stopped, for the emitter.
    enum Stop {
        /// A unit of the emitter's (a failure, or a frame it decodes), taken out of the ring (its slot the emitter's),
        /// and its offset.
        case unit(UnitResult, offset: Int)
        /// Past the last unit (with the producer's failure, if it failed there), and the stream's decoded size.
        case end(Failure?, offset: Int)
        case stopped
    }

    /// `.xz`, Zstandard: what a copier does for a block's buffer, decided under the lock.
    enum Lookup {
        case ready(Int)
        /// Wait in the pool for block `n`'s buffer (this task holds `acquiring`).
        case acquire(Int)
        /// Another task is waiting in the pool.
        case wait
        case stopped
    }

    /// `.xz`, Zstandard: a unit a copier took from `assigned`, and what it does for its first block's buffer (decided
    /// in the same critical section; `nil` for a unit of no bytes).
    struct Copy {
        var unit: Assigned
        var lookup: Lookup?
    }

    /// `.xz`, Zstandard: bytes a copier wrote into a block and hasn't counted yet (``Results/BlockEntry/remaining``):
    /// counted in its next critical section, before it decides anything there (to wait, above all), and the blocks
    /// that fills queued before it waits for anything.
    struct Written {
        var block: Int
        var count: Int
    }

    /// LZ4: the content hash of the frame being hashed (its bytes from its start to `hashed`, a decoded offset).
    struct ContentHash {
        var state = XXHash32()
        var hashed = 0
    }

    /// LZ4: where a frame ends in the decoded stream, and its content checksum (`nil`: the frame has none here, decoded
    /// in order, which checked it).
    struct FrameCheck {
        var end: Int
        var expected: UInt32?
    }

    /// LZ4: the push token holder's content hash, and the next frame end it stops at (`Int.max`: none recorded yet).
    struct Hasher {
        var hash: ContentHash
        var next: FrameCheck
    }

    /// A full block taken for queueing with the push token, and (LZ4) the content hash that goes with the token.
    struct Push {
        var block: Published
        var hasher: Hasher?
    }

    /// bzip2: the block the emitter is filling.
    struct Cursor {
        var index = 0
        var rawOffset = 0
        var buffer = -1
        var filled = 0
    }

    init(
        stage: Stage, file: Range<Int>, plan: Plan, sizing: BlockPoolSizing, blockSize: Int, decoders: Int, slotCount: Int,
        slotCapacity: Int, readCapacity: Int
    ) {
        self.stage = stage
        self.file = file
        self.plan = plan
        pool = BlockBufferPool(sizing: sizing, blockCapacity: blockSize)
        queue = AsyncQueue(capacity: max(1, sizing.bufferCount))
        decoderCount = decoders
        self.slotCapacity = slotCapacity
        self.readCapacity = readCapacity
        // Unsafe: only whether the stage maps its input is read.
        let reads = unsafe Self.mappedInput(stage: stage, file: file) == nil
        slots = AsyncBufferPool(count: slotCount, stride: slotCapacity, waiters: decoders, extraByteCount: reads ? decoders * readCapacity : 0)
        jobs = StartedJobs(capacity: decoders * 2 + 2, workerLimit: decoders)
        // bzip2's emitter copies its blocks itself: no offsets or block entries.
        let copies = if case .bzip2 = plan { false } else { true }
        copiesInDecoders = copies
        (framed, hashesContent) = if case let .lz4(_, checksums) = plan { (true, checksums) } else { (false, false) }
        results = Mutex(Results(count: slotCount, blocks: copies ? pool.count : 0, waiters: copies ? decoders + 1 : 1, checks: hashesContent ? 16 : 0))
        wasteBudget = file.count / 4 + (8 << 20)
    }

    /// Slot `slot`'s first byte (`slotCapacity` bytes from it are the slot's).
    @unsafe @inline(__always)
    func slotBase(_ slot: Int) -> UnsafeMutableRawPointer {
        // Unsafe: a pointer into the slots' storage. Safe: the pool checks `slot` is one of its buffers.
        unsafe slots.pointer(slot)
    }

    // MARK: Running

    public nonisolated(nonsending) func run() async {
        // Each task (this one, the emitter, each decoder) first reserves room for its calls' async frames, which
        // otherwise took a slab of the task allocator's (a malloc) for every KiB the calls went deeper: 2–4 a task.
        // What follows it is a function of its own: a frame made before it takes a slab anyway.
        await reserveTaskStack()
        await runTasks()
    }

    /// ``run()``'s body.
    @inline(never)
    nonisolated(nonsending) func runTasks() async {
        // The producer runs here and starts the decoders as it queues units (``queue(_:_:_:)``); the emitter is a child.
        // The throwing group, though nothing throws: the other boxes each child's closure once more, to make it throwing.
        let started = try? await withThrowingDiscardingTaskGroup(returning: Int.self) { group in
            group.addTask {
                await reserveTaskStack()
                await self.emit()
            }
            var starts = WorkerStarts(decoderTask)
            await produce(&group, &starts)
            return starts.started
        }
        decodersStarted.store(started ?? 0, ordering: .relaxed)
        // Every task has ended. Units published after the emitter stopped taking them, units assigned and not copied
        // (stopped), and blocks taken and not queued.
        while let slot = results.withLock({ Self.takeLeftoverSlot(&$0) }) {
            releaseSlot(slot)
        }
        while let buffer = results.withLock({ Self.takeLeftoverBuffer(&$0) }) {
            pool.release(buffer)
        }
    }

    /// Queues `job` for the decoders, then starts one per unit queued (up to the count): the producer's
    /// only way to queue.
    nonisolated(nonsending) func queue(_ job: UnitJob, _ group: inout ThrowingDiscardingTaskGroup<any Error>, _ starts: inout WorkerStarts) async -> Bool {
        await starts.push(job, to: jobs, &group)
    }

    /// Every decoder task's work, one closure for them all (`ChildTaskBody`: each takes its index as it runs,
    /// ``takeDecoderIndex()``). Its body is its plan's function (``decodeXZ()`` and the others): its frame then holds only
    /// that plan's locals (one function for every plan, or one dispatching to them, was a frame more than the task
    /// allocator's first slab holds: a malloc per decoder task).
    var decoderTask: ChildTaskBody {
        switch plan {
        case .xz:
            {
                await reserveTaskStack()
                await self.decodeXZ()
            }
        case .lzip:
            {
                await reserveTaskStack()
                await self.decodeLzip()
            }
        case .zstd:
            {
                await reserveTaskStack()
                await self.decodeZstd()
            }
        case .bzip2:
            {
                await reserveTaskStack()
                await self.decodeBZip2()
            }
        case .lz4:
            {
                await reserveTaskStack()
                await self.decodeLZ4()
            }
        }
    }

    static func takeLeftoverSlot(_ state: inout Results) -> Int? {
        for position in 0..<state.ring.count {
            if let result = state.ring[position].result {
                state.ring[position].result = nil
                return result.slot
            }
        }
        return state.popAssigned()?.slot
    }

    static func takeLeftoverBuffer(_ state: inout Results) -> Int? {
        while state.takenBlocks < state.acquiredBlocks {
            let position = state.takenBlocks % state.blocks.count
            let buffer = state.blocks[position].buffer
            state.blocks[position] = BlockEntry()
            state.takenBlocks += 1
            if buffer >= 0 { return buffer }
        }
        return nil
    }

    /// The emitter: hands out the units' bytes in order, then ends the consumer's queue (or stops with the failure).
    nonisolated(nonsending) func emit() async {
        var cursor = Cursor()
        do throws(Failure) {
            switch plan {
            case .xz, .zstd, .lzip, .lz4:
                try await emitUnits()
            case .bzip2:
                try await emitBZip2(&cursor)
                try await finishOutput(&cursor)
            }
            // All of it, for progress (indexes, footers, and trailing bytes included), as the source decoding in order
            // counts it.
            consumedInput.store(file.count, ordering: .relaxed)
        } catch {
            if cursor.buffer >= 0 { pool.release(cursor.buffer) }
            stop(error)
            return
        }
        // Done: the producer and decoders stop (bzip2's trailing bytes aren't scanned), and the consumer drains the
        // queue, then gets `nil` (not stopped: a stream with trailing bytes is whole).
        finished.store(true, ordering: .relaxed)
        closeResults()
        jobs.close()
        slots.close()
        queue.close()
    }

    // MARK: Consuming

    public nonisolated(nonsending) func nextBlock() async throws(Failure) -> DecodedBlock? {
        let started = MonotonicClock.now
        let block = await queue.pop()
        counters.wait.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        if let block {
            return DecodedBlock(index: block.index, buffer: BlockBufferPool.Buffer(adopting: block.buffer, in: pool), rawOffset: block.rawOffset, rawSize: block.rawSize)
        }
        if let failure = failure.failure { throw failure }
        if stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
        return nil
    }

    public func stop(_ failure: Failure?) {
        self.failure.record(failure ?? Failure(.cancelled))
        stopped.store(true, ordering: .relaxed)
        finished.store(true, ordering: .relaxed)
        pool.close()
        queue.close()
        jobs.close()
        slots.close()
        closeResults()
    }

    public func releaseUnconsumed() {
        queue.drain { pool.release($0.buffer) }
    }

    /// Ends the emitter's wait and the copiers' waits for buffers, and makes later publishing release its slot.
    func closeResults() {
        let emitter: Continuation<Void, Never>? = results.withLock { state in
            state.closed = true
            state.wants = .nothing
            return state.emitter.take()
        }
        emitter?.resume()
        // Closed: no copier starts waiting again, so this ends.
        resumeBlockWaiters(upTo: .max)
    }

    /// Resumes up to `limit` copiers waiting for a block's buffer, oldest first: taken from the queue a batch per
    /// critical section (one each was a lock per waiter), resumed outside it.
    func resumeBlockWaiters(upTo limit: Int) {
        var left = limit
        while left > 0 {
            var batch = InlineArray<16, Continuation<Void, Never>?> { _ in nil }
            let want = min(16, left)
            let taken = results.withLock { state -> Int in
                var count = 0
                while count < want, let waiter = state.blockWaiters.popFirst() {
                    batch[count] = consume waiter
                    count += 1
                }
                return count
            }
            for index in 0..<taken {
                if let waiter = batch[index].take() { waiter.resume() }
            }
            if taken < want { return }
            left -= taken
        }
    }

    func releaseSlot(_ slot: Int) {
        slotsHeld.subtract(1, ordering: .relaxed)
        slots.release(slot)
    }

    // MARK: The ring

    /// Publishes a decoded unit (or its failure) for the emitter; `.xz` and Zstandard: and advances the frontier over it
    /// and the published units after it, for copiers, taking the first of those assigned (and its first block's
    /// lookup) in the same critical section, for the caller to copy (``copyAssigned(first:)``, which it runs next).
    func publish(_ result: UnitResult) -> Copy? {
        var accepted = true
        var emitter: Continuation<Void, Never>?
        let first: Copy? = results.withLock { state in
            guard !state.closed else {
                accepted = false
                return nil
            }
            state.ring[result.job.index % state.ring.count].result = result
            guard copiesInDecoders else {
                emitter = state.takeEmitterIfReady()
                return nil
            }
            advance(&state)
            emitter = state.takeEmitterIfReady()
            return takeCopy(&state)
        }
        if !accepted { releaseSlot(result.slot) }
        emitter?.resume()
        return first
    }

    /// The producer is done: `count` units, and its failure after them, if any.
    func finishProducing(_ count: Int, failure: Failure? = nil) {
        unitsProduced.store(count, ordering: .relaxed)
        let emitter: Continuation<Void, Never>? = results.withLock { state in
            state.endIndex = count
            state.producerFailure = failure
            return state.takeEmitterIfReady()
        }
        emitter?.resume()
        jobs.close()
    }

    /// Waits (the emitter) until `wants` holds (or the source is stopped), checking it first under the lock: whoever
    /// changes what it depends on checks it too, under the same lock (``Results/takeEmitterIfReady()``), so no wakeup
    /// is lost.
    nonisolated(nonsending) func waitAsEmitter(for wants: Wants) async {
        await wait(in: results) { state, continuation in
            if state.satisfies(wants) { return () }
            precondition(state.emitter == nil, "ParallelStreamSource: one emitter")
            state.emitter = continuation.take()
            state.wants = wants
            return nil
        }
    }

    /// bzip2: unit `index`, once it's published (taking it out of the ring: its slot is the emitter's to release), or
    /// the end.
    nonisolated(nonsending) func result(for index: Int) async -> Next {
        while true {
            if let next = results.withLock({ Self.take(index, &$0) }) { return next }
            await waitAsEmitter(for: .unit(index))
        }
    }

    static func take(_ index: Int, _ state: inout Results) -> Next? {
        let position = index % state.ring.count
        if let result = state.ring[position].result, result.job.index == index {
            state.ring[position].result = nil
            return .result(result)
        }
        if state.closed { return .stopped }
        if index >= state.endIndex { return .end(state.producerFailure) }
        return nil
    }

    // MARK: Copying in the decoders (`.xz`, Zstandard)

    /// Moves the frontier over every published, decoded unit from it, giving each its offset and queueing it for a
    /// copier (its slot goes with it). Under the lock.
    func advance(_ state: inout Results) {
        while state.frontier < state.endIndex {
            let position = state.frontier % state.ring.count
            guard let result = state.ring[position].result, result.job.index == state.frontier, result.isCopyable else { return }
            if framed, let failure = checkFrame(result, &state) {
                // Not the frame its header says: the frontier stops at the unit, which the emitter reports.
                state.ring[position].result!.error = failure
                return
            }
            state.ring[position].result = nil
            state.appendAssigned(Assigned(slot: result.slot, offset: state.frontierOffset, count: result.produced))
            assignedHint.add(1, ordering: .relaxed)
            state.frontierOffset += result.produced
            state.frontier += 1
            // Progress in stream order, as the emitter counted it when it copied each unit.
            consumedInput.store(result.job.offset + result.job.count - file.lowerBound, ordering: .relaxed)
        }
    }

    /// LZ4: the frontier reaches `result`: its frame's bytes so far against its stated content size (more than it, or
    /// other than it at the frame's last unit: ``BytesError/mismatch``, as decoding in order finds), and at the frame's
    /// end, its content checksum: compared now for a frame of no bytes (the hash of nothing: no record, so files of
    /// many empty frames queue none) or when the hash already reached the frame's end (its last unit of no bytes, after
    /// blocks already queued; no task holds the token, so no earlier record is left), and otherwise recorded for the
    /// hash's holder. Under the lock; nothing changes when it fails.
    func checkFrame(_ result: UnitResult, _ state: inout Results) -> BytesError? {
        let job = result.job
        let decoded = (job.frameStart ? 0 : state.frameDecoded) + result.produced
        if job.contentSize >= 0, decoded > job.contentSize || (job.frameEnd && decoded != job.contentSize) { return .mismatch }
        if hashesContent, job.frameEnd {
            let end = state.frontierOffset + result.produced
            if decoded == 0 {
                if let expected = job.expected, expected != Self.emptyDigest { return .checksumMismatch }
            } else if !state.pushing, end <= state.hash.hashed {
                if let expected = job.expected, state.hash.state.digest != expected { return .checksumMismatch }
                state.hash.state = XXHash32()
            } else {
                state.appendCheck(FrameCheck(end: end, expected: job.expected))
            }
        }
        state.frameDecoded = decoded
        return nil
    }

    /// LZ4: the content checksum of a frame of no bytes.
    static var emptyDigest: UInt32 { 0x02CC_5D05 }

    /// Takes the oldest assigned unit and decides its first block's lookup, under the lock (`nil` if none is left, or the
    /// source is stopped).
    func takeCopy(_ state: inout Results) -> Copy? {
        guard !state.closed, let unit = state.popAssigned() else { return nil }
        assignedHint.subtract(1, ordering: .relaxed)
        // A unit of no bytes needs no block: looking one up could take a buffer (or the acquiring turn) for nothing.
        guard unit.count > 0 else { return Copy(unit: unit, lookup: nil) }
        return Copy(unit: unit, lookup: lookup(unit.offset / pool.blockCapacity, &state))
    }

    /// Counts `written` (if any) into its block, under the lock, taking the next full block to queue if no task holds
    /// the token (``pushInOrder(_:)`` queues it, outside the lock, before the caller waits for anything).
    func count(_ written: Written?, _ state: inout Results) -> Push? {
        guard let written else { return nil }
        state.blocks[written.block % state.blocks.count].remaining -= written.count
        return state.takePushable(capacity: pool.blockCapacity)
    }

    /// Copies assigned units out of their slots, oldest first, `first` (taken by the caller's last critical section)
    /// and then the others, until none is left (or the source is stopped: what's left is released when `run()` ends).
    /// Skips the lock when the advisory count says none is assigned and it has no bytes to count; it never returns
    /// with bytes it wrote uncounted.
    ///
    /// Each critical section counts the last unit's last bytes, takes the next unit, and looks up its first block: one
    /// lock for what was three (counting, popping, looking up), and none to find nothing.
    nonisolated(nonsending) func copyAssigned(first: Copy? = nil) async {
        var next = first
        var written: Written?
        while true {
            if next == nil {
                guard written != nil || assignedHint.load(ordering: .relaxed) > 0 else { return }
                let pending = written
                var pushable: Push?
                next = results.withLock { state in
                    pushable = count(pending, &state)
                    return takeCopy(&state)
                }
                written = nil
                // Queued before anything else (the next copy may wait for a buffer only the consumer gives back).
                if let pushable { await pushInOrder(pushable) }
                if next == nil { return }
            }
            guard let copy = next.take() else { return }
            // Unsafe: the unit's bytes in its slot, this task's (taken from `assigned`) until it releases it, below.
            // The pool checks the count is within the slot.
            let unit = unsafe slots.buffer(copy.unit.slot, count: copy.unit.count)
            written = await unsafe copyIn(UnsafeRawPointer(unit.baseAddress!), count: copy.unit.count, at: copy.unit.offset, firstLookup: copy.lookup)
            releaseSlot(copy.unit.slot)
        }
    }

    /// Copies `count` bytes into the blocks from decoded offset `offset`, in block order, queueing each block it fills
    /// (and those after it that are full) but the last it writes: returns that write, uncounted, for the caller to count
    /// in its next critical section (``count(_:_:)``), or `nil` (nothing written, or the source was stopped).
    /// `firstLookup`, if given, is the first block's lookup, decided in the caller's critical section.
    nonisolated(nonsending) func copyIn(_ source: UnsafeRawPointer, count: Int, at offset: Int, firstLookup: Lookup?) async -> Written? {
        let capacity = pool.blockCapacity
        var copied = 0
        var lookup = firstLookup
        var written: Written?
        while copied < count {
            let position = offset + copied
            let block = position / capacity
            let within = position - block * capacity
            let take = min(capacity - within, count - copied)
            if lookup == nil {
                // The last piece's bytes counted, and this one's block looked up, in one critical section.
                let pending = written
                var pushable: Push?
                lookup = results.withLock { state in
                    pushable = self.count(pending, &state)
                    return self.lookup(block, &state)
                }
                written = nil
                if let pushable { await pushInOrder(pushable) }
            }
            guard let buffer = await blockBuffer(block, lookup!) else { return nil }
            lookup = nil
            // Unsafe: `take` bytes of block `block` from `within` (its block capacity, within its pool buffer), written
            // by this task alone (no other unit has bytes there: the units' ranges are disjoint), from the source's
            // `count` (the caller's rule).
            unsafe (pool.blockBase(buffer) + within).copyMemory(from: source + copied, byteCount: take)
            copied += take
            written = Written(block: block, count: take)
        }
        return written
    }

    /// Copies `count` bytes into the blocks from decoded offset `offset` and counts them all (``copyIn(_:count:at:firstLookup:)``,
    /// then its last write): `false` if the source was stopped.
    nonisolated(nonsending) func copyInCounted(_ source: UnsafeRawPointer, count: Int, at offset: Int) async -> Bool {
        guard count > 0 else { return true }
        // Unsafe: the caller's `count` bytes, its rule.
        guard let written = await unsafe copyIn(source, count: count, at: offset, firstLookup: nil) else { return false }
        let pushable = results.withLock { self.count(written, &$0) }
        if let pushable { await pushInOrder(pushable) }
        return true
    }

    /// Block `block`'s pool buffer, taken in block order (the file's header says why and how), from what a lookup under
    /// the lock decided (`lookup`, looked up again after each wait): `nil` if the source was stopped. The caller has
    /// counted every byte it wrote before the lookup (a wait for a buffer may need the blocks they fill queued).
    nonisolated(nonsending) func blockBuffer(_ block: Int, _ lookup: Lookup) async -> Int? {
        var decided = lookup
        while true {
            switch decided {
            case let .ready(buffer):
                return buffer
            case .stopped:
                return nil
            case let .acquire(target):
                // This task alone takes buffers now (`acquiring`): block `target`'s, the next in order.
                var taken = -1
                if let buffer = await pool.acquire() { taken = buffer.detach() }
                var next = Lookup.stopped
                let waiting = results.withLock { state -> Int in
                    if taken >= 0 { install(taken, as: target, &state) }
                    state.acquiring = false
                    // This task's block looked up again in the same critical section (it was a second): ready now,
                    // or the next buffer this task takes, as any task finding the turn free would.
                    if taken >= 0 { next = self.lookup(block, &state) }
                    return state.blockWaiters.count
                }
                // Those waiting now look again (at most as many as waited: one that comes back to wait isn't woken
                // twice), taken from the queue in one critical section.
                resumeBlockWaiters(upTo: waiting)
                // The pool is closed only by `stop`.
                if taken < 0 { return nil }
                decided = next
                continue
            case .wait:
                await wait(in: results) { state, continuation in
                    // Checked again under the lock the acquiring task (and `closeResults`) takes to wake waiters.
                    if state.closed || block < state.acquiredBlocks || !state.acquiring { return () }
                    state.blockWaiters.append(continuation.take()!)
                    return nil
                }
            }
            decided = results.withLock { self.lookup(block, &$0) }
        }
    }

    /// What a copier does for block `block`'s buffer: it has one, or the pool's free buffers are taken for the blocks
    /// up to it now, or this task waits in the pool for the next, or for the task that does. Under the lock.
    func lookup(_ block: Int, _ state: inout Results) -> Lookup {
        if state.closed { return .stopped }
        // Taken, and not queued: this task has bytes still to write there.
        if block < state.acquiredBlocks { return .ready(state.blocks[block % state.blocks.count].buffer) }
        if state.acquiring { return .wait }
        while state.acquiredBlocks <= block, let buffer = pool.tryAcquire() {
            install(buffer.detach(), as: state.acquiredBlocks, &state)
        }
        if block < state.acquiredBlocks { return .ready(state.blocks[block % state.blocks.count].buffer) }
        state.acquiring = true
        return .acquire(state.acquiredBlocks)
    }

    /// Records buffer `buffer` as block `block`'s, the next in order. Under the lock.
    func install(_ buffer: Int, as block: Int, _ state: inout Results) {
        precondition(block == state.acquiredBlocks, "ParallelStreamSource: blocks taken out of order")
        let position = block % state.blocks.count
        precondition(state.blocks[position].buffer < 0, "ParallelStreamSource: more blocks taken than the pool holds")
        state.blocks[position] = BlockEntry(buffer: buffer, remaining: state.size(of: block, capacity: pool.blockCapacity))
        state.acquiredBlocks += 1
    }

    /// Queues `first` for the consumer, then every block after it that's full, holding the token (taken with `first`)
    /// until none is: a block that fills meanwhile is queued here, not by its copier, which found the token taken.
    ///
    /// LZ4: each block is hashed into its frames' content checksums first (outside the lock; ``hash(_:_:)``). A frame
    /// whose checksum fails stops the source with its failure, naming the block it ends in (that block not queued if
    /// its end was known when the block was hashed); the block isn't counted as queued, so the emitter can't end the
    /// stream first.
    nonisolated(nonsending) func pushInOrder(_ first: Push) async {
        let capacity = pool.blockCapacity
        var next: Push? = first
        while let push = next {
            let block = push.block
            // The hash, this task's while it holds the token (handed over with the block by the critical section that
            // took the token).
            var hasher = push.hasher
            var matches = true
            if hasher != nil { matches = hash(block, &hasher!) }
            // Never waits: the queue has room for every buffer of the pool.
            let queued = matches ? await queue.push(block) : false
            // Stopped (the queue no longer takes blocks), or not handed out.
            if !queued { pool.release(block.buffer) }
            var emitter: Continuation<Void, Never>?
            next = results.withLock { state in
                if queued { observer?(.published(block: block.index)) }
                if let held = hasher {
                    state.hash = held.hash
                    // Frames ending where the hash reached, recorded while it hashed.
                    if matches { matches = state.checkReached() }
                    // A checksum failed: the token is kept, so no other copier hashes or queues a later block and
                    // stops the source naming it (`stop`'s close wakes every waiter).
                    guard matches else { return nil }
                }
                state.pushing = false
                state.publishedBlocks += 1
                let following = state.takePushable(capacity: capacity)
                emitter = state.takeEmitterIfReady()
                return following
            }
            emitter?.resume()
            if !matches {
                stop(Failure(.decoding(.checksumMismatch, block: block.index, kind: .stream)))
                return
            }
        }
    }

    /// LZ4: hashes `block`'s bytes into their frames' content hashes (outside the lock: the token's holder alone hashes),
    /// comparing each frame that ends in it with its checksum and starting the next: `false` at one that differs.
    ///
    /// Every frame ending before the block's end is recorded by the time the block is full (the bytes after it are
    /// later units', given offsets after the frame's last); one ending at the block's end may be recorded later, and is
    /// checked under the lock when it is (``Results/checkReached()``).
    func hash(_ block: Published, _ hasher: inout Hasher) -> Bool {
        let end = block.rawOffset + block.rawSize
        var at = block.rawOffset
        while true {
            let stop = min(hasher.next.end, end)
            if stop > at {
                // Unsafe: bytes of the block's pool buffer, filled (the block is full) and this task's until it's
                // queued.
                hasher.hash.state.update(unsafe RawSpan(_unsafeStart: pool.blockBase(block.buffer) + (at - block.rawOffset), byteCount: stop - at))
                at = stop
            }
            hasher.hash.hashed = at
            guard hasher.next.end <= at else { return true }
            if let expected = hasher.next.expected, hasher.hash.state.digest != expected { return false }
            hasher.hash.state = XXHash32()
            hasher.next = results.withLock { state in
                state.popCheck()
                return state.nextCheck ?? FrameCheck(end: .max)
            }
        }
    }

    /// The emitter: waits for the frontier to stop at a unit of its own (taking it out of the ring), at the end, or for
    /// the source to stop, copying assigned units meanwhile.
    nonisolated(nonsending) func frontierStop() async -> Stop {
        while true {
            await copyAssigned()
            if let stop = results.withLock({ Self.takeStop(&$0) }) { return stop }
            await waitAsEmitter(for: .frontier)
        }
    }

    static func takeStop(_ state: inout Results) -> Stop? {
        if state.closed { return .stopped }
        if state.frontier >= state.endIndex { return .end(state.producerFailure, offset: state.frontierOffset) }
        let position = state.frontier % state.ring.count
        guard let result = state.ring[position].result, result.job.index == state.frontier, !result.isCopyable else { return nil }
        state.ring[position].result = nil
        return .unit(result, offset: state.frontierOffset)
    }

    /// The emitter: waits until the blocks before `count` are queued for the consumer (every unit before them copied,
    /// helping with the copies), so a failure after them is reported after them.
    nonisolated(nonsending) func awaitPublished(_ count: Int) async throws(Failure) {
        while true {
            await copyAssigned()
            let done: Bool? = results.withLock { state in state.closed ? nil : state.publishedBlocks >= count }
            guard let done else { throw Failure(.cancelled) }
            if done { return }
            await waitAsEmitter(for: .published(count))
        }
    }

    /// The emitter, past the last unit: the stream's size is `end`, so the last block is full with the bytes it has;
    /// waits for every block to be queued.
    nonisolated(nonsending) func finishCopies(end: Int) async throws(Failure) {
        let capacity = pool.blockCapacity
        let first: Push? = results.withLock { state in
            state.end = end
            // The last block, if it's partial and taken, waits for no more bytes than the stream has.
            let last = end / capacity
            if end % capacity != 0, last < state.acquiredBlocks {
                state.blocks[last % state.blocks.count].remaining -= capacity - end % capacity
            }
            return state.takePushable(capacity: capacity)
        }
        if let first { await pushInOrder(first) }
        try await awaitPublished((end + capacity - 1) / capacity)
    }

    /// The emitter, after decoding the frontier's unit itself into `end`: the frontier moves past it, and over the
    /// units published since. LZ4: the hash restarts at its end (it decoded whole frames, their checksums checked as
    /// they were decoded); `false` if a frame's checksum then fails.
    func passInline(end: Int) -> Bool {
        results.withLock { state in
            state.frontierOffset = end
            state.frontier += 1
            if hashesContent {
                state.appendCheck(FrameCheck(end: end, expected: nil))
                if !state.pushing, !state.checkReached() { return false }
            }
            advance(&state)
            return true
        }
    }

    // MARK: Producing

    nonisolated(nonsending) func produce(_ group: inout ThrowingDiscardingTaskGroup<any Error>, _ starts: inout WorkerStarts) async {
        switch plan {
        case let .xz(blocks):
            for (index, block) in blocks.enumerated() {
                guard !finished.load(ordering: .relaxed) else { return }
                let job = UnitJob(
                    index: index, offset: file.lowerBound + block.offset, count: block.storedSize, rawSize: block.uncompressedSize,
                    unpadded: block.unpaddedSize, check: block.check
                )
                guard await queue(job, &group, &starts) else { return }
            }
            finishProducing(blocks.count)
        case let .lzip(members):
            for (index, member) in members.enumerated() {
                guard !finished.load(ordering: .relaxed) else { return }
                let job = UnitJob(index: index, offset: file.lowerBound + member.offset, count: member.memberSize, rawSize: member.dataSize)
                guard await queue(job, &group, &starts) else { return }
            }
            finishProducing(members.count)
        case .zstd:
            await produceFrames(&group, &starts)
        case .bzip2:
            await produceBZip2Matches(&group, &starts)
        case let .lz4(unitTarget, contentChecksums):
            await produceLZ4Units(unitTarget: unitTarget, contentChecksums: contentChecksums, &group, &starts)
        }
    }

    /// The producer's header window's bytes (Zstandard's and LZ4's walks, when the stage reads its input).
    static var headerWindow: Int { 64 << 10 }

    /// `count` bytes at file `offset` (at most 4 KiB, within the file, and past the last offset asked for): in the
    /// mapping, or in `window`, read into it first if they aren't there (`place`: the window's place in the file, and
    /// the offset last asked for). Valid until the next call.
    ///
    /// A refill reads 64 KiB after a block under 8 KiB (headers that close share a read: a `pread` per 3-byte Zstandard
    /// block header was 2,521 calls for a 32 MiB stream of 4.5 KB blocks, against 131 in order; 64 KiB reads made 476,
    /// 4 KiB reads 1,350), otherwise 4 KiB: past larger blocks a read per header costs less than copying the blocks
    /// between them.
    @unsafe
    func readHeader(
        _ offset: Int, _ count: Int, mapped: UnsafeRawBufferPointer?, window: RawStorage?, _ place: inout (start: Int, count: Int, last: Int)
    ) throws(Failure) -> UnsafeRawPointer {
        // Unsafe: within the stream's mapping (`offset + count` is within the file: the caller's rule).
        if let mapped = unsafe mapped { return unsafe mapped.baseAddress! + (offset - file.lowerBound) }
        let window = window!
        let gap = offset - place.last
        place.last = offset
        if offset >= place.start, offset + count <= place.start + place.count {
            // Unsafe: within the window's filled bytes (checked).
            return unsafe UnsafeRawPointer(window.base + (offset - place.start))
        }
        let fill = min(gap < 8 << 10 ? Self.headerWindow : 4 << 10, file.upperBound - offset)
        // Unsafe: the window storage's first `fill` bytes (at most its capacity), this task's own.
        try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(start: window.base, count: fill))
        place.start = offset
        place.count = fill
        return unsafe UnsafeRawPointer(window.base)
    }

    /// Walks the Zstandard frames (skippable frames skipped), queueing each; a frame too large for a slot, or the rest
    /// from anything that doesn't walk as a frame, is queued to be decoded in order by the emitter.
    nonisolated(nonsending) func produceFrames(_ group: inout ThrowingDiscardingTaskGroup<any Error>, _ starts: inout WorkerStarts) async {
        var index = 0
        var position = file.lowerBound
        // The headers are read through a window of the file, refilled only when a header falls outside it: a read per
        // 3-byte block header was a `pread` each through a file stage (2,521 calls for a 32 MiB stream of 4.5 KB
        // blocks, against 131 in order). A refill reads 64 KiB after a block under 8 KiB (headers that close share a
        // read: 476 calls; 4 KiB reads left 1,350), otherwise 4 KiB: past larger blocks a read per header costs less
        // than copying the blocks between them.
        //
        // When the stage maps its input, the headers are read where they are: no reads, and no window (the reads were
        // ~540 `pread`s per 8 MiB of a file of small blocks).
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        let window: RawStorage? = unsafe mapped == nil ? RawStorage(byteCount: Self.headerWindow, alignment: RawStorage.small) : nil
        // The window's place in the file, and the offset last asked for (the block before a header is the distance).
        var place = (start: 0, count: 0, last: file.lowerBound)
        // Unsafe: headers in the mapping or the window, each read before the next call (`readHeader`'s rule).
        @unsafe func read(_ offset: Int, _ count: Int, _ place: inout (start: Int, count: Int, last: Int)) throws(Failure) -> UnsafeRawPointer {
            try unsafe readHeader(offset, count, mapped: mapped, window: window, &place)
        }
        do throws(Failure) {
            while position < file.upperBound {
                guard !finished.load(ordering: .relaxed) else { return }
                // The frame at `position`: its size and bound, or `nil` for the rest decoded in order.
                var frame: (size: Int, bound: Int, skippable: Bool)?
                walk: do {
                    let available = file.upperBound - position
                    let headerCount = min(18, available)
                    // Unsafe: the header's bytes, valid until the next read (a span used only here).
                    let at = try unsafe read(position, headerCount, &place)
                    guard let parsed = try? unsafe ZstdFrameHeader(parsing: RawSpan(_unsafeStart: at, byteCount: headerCount)) else { break walk }
                    if parsed.isSkippable {
                        let size = Int(parsed.contentSize ?? 0)
                        guard size <= available - 8 else { break walk }
                        frame = (8 + size, 0, true)
                        break walk
                    }
                    guard case let .zstd(maximumWindowSize, _) = plan, parsed.dictionaryID == 0, parsed.windowSize <= UInt64(maximumWindowSize) else {
                        break walk
                    }
                    let blockMaximum = parsed.blockSizeMaximum
                    var offset = parsed.headerSize
                    var bound = 0
                    while true {
                        guard available - offset >= 3 else { break walk }
                        // Unsafe: the block header's 3 bytes, valid until the next read (a span used only here).
                        let at = try unsafe read(position + offset, 3, &place)
                        let bytes = unsafe RawSpan(_unsafeStart: at, byteCount: 3)
                        let blockHeader = Int(bytes.byte(at: 0)) | Int(bytes.byte(at: 1)) << 8 | Int(bytes.byte(at: 2)) << 16
                        offset += 3
                        let size = blockHeader >> 3
                        switch (blockHeader >> 1) & 3 {
                        case 0:
                            guard size <= blockMaximum, size <= available - offset else { break walk }
                            offset += size
                            bound += size
                        case 1:
                            guard size <= blockMaximum, available - offset >= 1 else { break walk }
                            offset += 1
                            bound += size
                        case 2:
                            guard size <= available - offset else { break walk }
                            offset += size
                            bound += blockMaximum
                        default:
                            break walk
                        }
                        if blockHeader & 1 != 0 { break }
                    }
                    if parsed.hasChecksum {
                        guard available - offset >= 4 else { break walk }
                        offset += 4
                    }
                    // The content size, if stated, bounds it as well.
                    if let contentSize = parsed.contentSize { bound = Int(min(UInt64(bound), contentSize)) }
                    frame = (offset, bound, false)
                }
                guard let frame else {
                    // The rest, decoded in order: the streaming decoder reports what's wrong (or decodes it).
                    _ = await queue(UnitJob(index: index, offset: position, count: file.upperBound - position, inline: true), &group, &starts)
                    index += 1
                    break
                }
                if frame.skippable {
                    position += frame.size
                    continue
                }
                let inline = frame.bound > slotCapacity || frame.size > readCapacity
                guard await queue(UnitJob(index: index, offset: position, count: frame.size, rawSize: frame.bound, inline: inline), &group, &starts) else { return }
                index += 1
                position += frame.size
            }
            finishProducing(index)
        } catch {
            finishProducing(index, failure: error)
        }
    }

    /// Walks the LZ4 frames' headers and block headers (skippable frames skipped), queueing each frame's independent
    /// blocks in runs (``lz4ClosesUnit(bound:bytes:blockBound:blockBytes:target:)``); a frame of linked blocks, with
    /// blocks larger than a run, or whose content checksum flag differs from the first frame's, is queued whole to be
    /// decoded in order by the emitter, and so is the rest of the file from anything that doesn't walk as a frame (a
    /// legacy frame, a dictionary, a header that doesn't check out: the streaming decoder reports it, or decodes it). A
    /// block header past its frame's largest block or the file's end, after runs of its frame were queued, is queued as
    /// a unit failing as decoding in order fails there. Frames' content checksums waiting for the hash are bounded
    /// (``maximumPendingChecks``, and as many frames as are walked between looks): past it, the rest in order.
    nonisolated(nonsending) func produceLZ4Units(unitTarget: Int, contentChecksums: Bool, _ group: inout ThrowingDiscardingTaskGroup<any Error>, _ starts: inout WorkerStarts) async {
        var index = 0
        var framesWalked = 0
        var position = file.lowerBound
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        let window: RawStorage? = unsafe mapped == nil ? RawStorage(byteCount: Self.headerWindow, alignment: RawStorage.small) : nil
        var place = (start: 0, count: 0, last: file.lowerBound)
        do throws(Failure) {
            frames: while position < file.upperBound {
                guard !finished.load(ordering: .relaxed) else { return }
                let available = file.upperBound - position
                // A failure to queue after the frame's runs (and the runs before it), or `nil` for the rest decoded in
                // order from `position`.
                var failure: BytesError?
                walk: do {
                    guard available >= 4 else { break walk }
                    // Unsafe: the magic's 4 bytes (within the file: checked), valid until the next read.
                    let magic = try UInt32(littleEndian: unsafe readHeader(position, 4, mapped: mapped, window: window, &place).loadUnaligned(as: UInt32.self))
                    if magic & 0xFFFF_FFF0 == LZ4FrameDescriptor.skippableMagic {
                        guard available >= 8 else { break walk }
                        // Unsafe: the skippable frame's size, 4 bytes within the file (checked).
                        let size = try Int(UInt32(littleEndian: unsafe readHeader(position + 4, 4, mapped: mapped, window: window, &place).loadUnaligned(as: UInt32.self)))
                        guard size <= available - 8 else { break walk }
                        position += 8 + size
                        continue frames
                    }
                    guard magic == LZ4FrameDescriptor.magic else { break walk }
                    // Frames' checksums waiting for the hash, looked at every 256 frames: past the most, the rest in
                    // order (a hostile file of tiny frames records one per frame in a pool's worth of bytes).
                    framesWalked += 1
                    if hashesContent, framesWalked & 255 == 0, results.withLock({ $0.pendingChecks }) >= maximumPendingChecks { break walk }
                    let headerCount = min(LZ4FrameDescriptor.maximumSize, available)
                    // Unsafe: the header's bytes (within the file), valid until the next read (a span used only here).
                    let at = try unsafe readHeader(position, headerCount, mapped: mapped, window: window, &place)
                    guard let frame = try? unsafe LZ4FrameDescriptor(parsing: RawSpan(_unsafeStart: at, byteCount: headerCount)), !frame.hasDictionary else {
                        break walk
                    }
                    let runs = frame.independentBlocks && frame.contentChecksum == contentChecksums && frame.blockMaximum <= unitTarget
                    let checksumSize = frame.blockChecksums ? 4 : 0
                    var offset = frame.size
                    // The run being gathered: where it starts in the file, its decoded bound and its bytes, and whether
                    // it's the frame's first.
                    var run = (start: position + offset, bound: 0, bytes: 0, first: true)
                    var expected: UInt32?
                    // The frame's stored bytes so far: what a stated content size leaves is at most the size less them.
                    var stored = 0
                    blocks: while true {
                        guard available - offset >= 4 else {
                            failure = .insufficientData
                            break blocks
                        }
                        // Unsafe: the block header's 4 bytes (within the file: checked), valid until the next read.
                        let value = try UInt32(littleEndian: unsafe readHeader(position + offset, 4, mapped: mapped, window: window, &place).loadUnaligned(as: UInt32.self))
                        if value == 0 {
                            offset += 4
                            guard frame.contentChecksum else { break blocks }
                            guard available - offset >= 4 else {
                                failure = .insufficientData
                                break blocks
                            }
                            // Unsafe: the content checksum's 4 bytes (within the file: checked).
                            expected = try UInt32(littleEndian: unsafe readHeader(position + offset, 4, mapped: mapped, window: window, &place).loadUnaligned(as: UInt32.self))
                            offset += 4
                            break blocks
                        }
                        let size = Int(value & 0x7FFF_FFFF)
                        let blockBytes = 4 + size + checksumSize
                        guard size <= frame.blockMaximum else {
                            failure = .invalidValue
                            break blocks
                        }
                        guard blockBytes <= available - offset else {
                            failure = .insufficientData
                            break blocks
                        }
                        if runs {
                            let blockBound = Self.lz4BlockBound(header: value, frame: frame, storedBefore: stored)
                            if value & 0x8000_0000 != 0 { stored += size }
                            if run.bytes > 0, Self.lz4ClosesUnit(bound: run.bound, bytes: run.bytes, blockBound: blockBound, blockBytes: blockBytes, target: unitTarget) {
                                let job = UnitJob(
                                    index: index, offset: run.start, count: position + offset - run.start, rawSize: run.bound, blockMaximum: frame.blockMaximum,
                                    blockChecksums: frame.blockChecksums, frameStart: run.first, contentSize: frame.contentSize ?? -1
                                )
                                guard await queue(job, &group, &starts) else { return }
                                index += 1
                                run = (position + offset, 0, 0, false)
                            }
                            run.bound += blockBound
                            run.bytes += blockBytes
                        }
                        offset += blockBytes
                    }
                    if !runs {
                        // Linked blocks, too large for a run, or a checksum flag of its own: the frame in order (the rest,
                        // if it doesn't walk to its end).
                        guard failure == nil else { break walk }
                        guard await queue(UnitJob(index: index, offset: position, count: offset, rawSize: 0, inline: true), &group, &starts) else { return }
                        index += 1
                        position += offset
                        continue frames
                    }
                    // Nothing of the frame queued yet: it's decoded in order from its start (which reports the failure).
                    if failure != nil, run.first { break walk }
                    let job = UnitJob(
                        index: index, offset: run.start, count: position + offset - run.start, rawSize: run.bound, blockMaximum: frame.blockMaximum,
                        blockChecksums: frame.blockChecksums, frameStart: run.first, frameEnd: failure == nil, contentSize: frame.contentSize ?? -1,
                        expected: expected
                    )
                    guard await queue(job, &group, &starts) else { return }
                    index += 1
                    position += offset
                    if let failure {
                        // Decoding in order fails here, after the frame's blocks before it.
                        guard await queue(UnitJob(index: index, offset: position, count: 0, failure: failure), &group, &starts) else { return }
                        index += 1
                        break frames
                    }
                    continue frames
                }
                // The rest, decoded in order: the streaming decoder reports what's wrong (or decodes it).
                _ = await queue(UnitJob(index: index, offset: position, count: file.upperBound - position, inline: true), &group, &starts)
                index += 1
                break
            }
            finishProducing(index)
        } catch {
            finishProducing(index, failure: error)
        }
    }

    /// The bytes from a bzip2 block's start that may be its: its largest size, and the next 8 bytes.
    static var bzip2Reach: Int { BZip2BlockDecoder.maximumCompressedSize + 16 }

    /// Scans the stream for bzip2's block magic and queues each match, its bytes up to the next match (and 8 bytes) or
    /// the largest block's size, whichever comes first.
    nonisolated(nonsending) func produceBZip2Matches(_ group: inout ThrowingDiscardingTaskGroup<any Error>, _ starts: inout WorkerStarts) async {
        let chunk = max(64, scanChunk)
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        let buffer: RawStorage? = unsafe mapped == nil ? RawStorage(byteCount: chunk) : nil
        var index = 0
        var pending: Int? // A match whose job waits for the next match.
        var searchFrom = file.lowerBound << 3
        var start = file.lowerBound
        func job(_ bit: Int, next: Int?) -> UnitJob {
            let offset = bit >> 3
            let reach = min(file.upperBound, offset + Self.bzip2Reach)
            let end = min(reach, next.map { ($0 >> 3) + 8 } ?? reach)
            return UnitJob(index: index, offset: offset, count: end - offset, bit: bit & 7, extendable: end < reach)
        }
        do throws(Failure) {
            while start < file.upperBound {
                guard !finished.load(ordering: .relaxed) else { return }
                let end = min(file.upperBound, start + chunk)
                let scanStarted = MonotonicClock.now
                // The chunk's bytes: mapped, or read.
                let base: UnsafeRawPointer
                if let mapped = unsafe mapped {
                    // Unsafe: within the mapping of the stream, which the stage keeps while the engine runs.
                    unsafe base = mapped.baseAddress! + (start - file.lowerBound)
                } else {
                    // Unsafe: `end - start` bytes (at most the chunk) of the scan buffer, this task's own.
                    try unsafe stage.read(at: start, into: UnsafeMutableRawBufferPointer(start: buffer!.base, count: end - start))
                    unsafe base = UnsafeRawPointer(buffer!.base)
                }
                // Unsafe: a span over the chunk's bytes, read above; it ends before the next read.
                let bytes = unsafe RawSpan(_unsafeStart: base, byteCount: end - start)
                var from = max(searchFrom, start << 3) - (start << 3)
                while let bit = BZip2BlockScan.next(in: bytes, fromBit: from) {
                    let absolute = (start << 3) + bit
                    if let previous = pending {
                        guard await queue(job(previous, next: absolute), &group, &starts) else { return }
                        index += 1
                    }
                    pending = absolute
                    searchFrom = absolute + 1
                    from = bit + 1
                }
                counters.read.add(MonotonicClock.nanoseconds(since: scanStarted), ordering: .relaxed)
                // A match with no other within a block's reach: its bytes are known.
                if let previous = pending, end >= (previous >> 3) + Self.bzip2Reach {
                    guard await queue(job(previous, next: nil), &group, &starts) else { return }
                    index += 1
                    pending = nil
                }
                if end == file.upperBound { break }
                // The next chunk overlaps this one by 7 bytes: a magic that didn't fit is found there.
                start = end - 7
            }
            if let previous = pending {
                guard await queue(job(previous, next: nil), &group, &starts) else { return }
                index += 1
            }
            finishProducing(index)
        } catch {
            finishProducing(index, failure: error)
        }
    }

    /// The stream's bytes, if the stage maps its input.
    @unsafe
    func mappedInput() -> UnsafeRawBufferPointer? {
        // Unsafe: the stage's mapping of the stream, valid while the engine's tasks run (its rule).
        unsafe Self.mappedInput(stage: stage, file: file)
    }

    // MARK: Decoding

    /// Decoder task `index`: takes a slot, then the next unit, and decodes it into the slot. Its codec is made for its
    /// first unit (the codecs allocate their workspaces when made): a decoder that gets none makes nothing.
    /// One function per plan (`run()` starts each task in its plan's).
    nonisolated(nonsending) func decodeXZ() async {
        let index = takeDecoderIndex()
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        // A read buffer of its own, only for a unit larger than its share of the slots' extra bytes (none is, as units are sized).
        var readBuffer: RawStorage?
        guard var next = await nextJob(copying: nil) else { return }
        var decoder = LZMA2Decoder()
        while true {
            let (slot, job) = next
            var result = UnitResult(job: job, slot: slot)
            let started = MonotonicClock.now
            do throws(Failure) {
                let input = try unsafe read(job, mapped: mapped, decoder: index, buffer: &readBuffer)
                // Unsafe: the slot's first `rawSize` bytes (at most its capacity: the largest block, which the pool
                // checks), this task's own until it's published; the input, valid for the call (read above, or
                // mapped).
                let output = unsafe slots.buffer(slot, count: job.rawSize)
                do throws(BytesError) {
                    try unsafe decoder.decodeXZBlock(RawSpan(_unsafeBytes: input), unpaddedSize: job.unpadded, check: job.check, into: output)
                    result.produced = job.rawSize
                } catch {
                    result.error = error
                }
            } catch {
                result.readFailure = error
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            let first = publish(result)
            guard let following = await nextJob(copying: first) else { return }
            next = following
        }
    }

    nonisolated(nonsending) func decodeLzip() async {
        let index = takeDecoderIndex()
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        var readBuffer: RawStorage?
        guard var next = await nextJob(copying: nil) else { return }
        var decoder = LZMA2Decoder()
        while true {
            let (slot, job) = next
            var result = UnitResult(job: job, slot: slot)
            let started = MonotonicClock.now
            do throws(Failure) {
                let input = try unsafe read(job, mapped: mapped, decoder: index, buffer: &readBuffer)
                // Unsafe: the slot's first `rawSize` bytes (at most its capacity: the largest member, which the pool
                // checks), this task's own until it's published; the input, valid for the call (read above, or
                // mapped).
                let output = unsafe slots.buffer(slot, count: job.rawSize)
                do throws(BytesError) {
                    try unsafe decoder.decodeLzipMember(RawSpan(_unsafeBytes: input), into: output)
                    result.produced = job.rawSize
                } catch {
                    result.error = error
                }
            } catch {
                result.readFailure = error
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            let first = publish(result)
            guard let following = await nextJob(copying: first) else { return }
            next = following
        }
    }

    nonisolated(nonsending) func decodeZstd() async {
        guard case let .zstd(_, sizeHint) = plan else { return }
        let index = takeDecoderIndex()
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        var readBuffer: RawStorage?
        guard var next = await nextJob(copying: nil) else { return }
        var decoder = ZstdDecoder()
        while true {
            let (slot, job) = next
            var result = UnitResult(job: job, slot: slot)
            let started = MonotonicClock.now
            if !job.inline {
                do throws(Failure) {
                    let input = try unsafe read(job, mapped: mapped, decoder: index, buffer: &readBuffer)
                    do throws(BytesError) {
                        // Unsafe: the slot (its capacity at least the frame's bound), this task's own until it's
                        // published; the input, valid for the call. Its window as decoding in order bounds it (the
                        // frame's, and the hint's): the same frames fail.
                        result.produced = try unsafe slots.withOutputRawSpan(slot) { output throws(BytesError) -> Int in
                            _ = try unsafe decoder.decompressAll(RawSpan(_unsafeBytes: input), into: &output, sizeHint: sizeHint)
                            return output.byteCount
                        }
                    } catch {
                        result.error = error
                    }
                } catch {
                    result.readFailure = error
                }
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            let first = publish(result)
            guard let following = await nextJob(copying: first) else { return }
            next = following
        }
    }

    nonisolated(nonsending) func decodeBZip2() async {
        let index = takeDecoderIndex()
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        var readBuffer: RawStorage?
        guard var next = await nextJob(copying: nil) else { return }
        var decoder = BZip2BlockDecoder()
        // Where a block's CRC is checked, its bytes expanded a piece at a time: made for the first block whose runs
        // overflow its slot (most streams have none).
        var check: RawStorage?
        while true {
            let started = MonotonicClock.now
            let result = unsafe decodeBZip2Unit(next.job, slot: next.slot, index, mapped, &readBuffer, &decoder, &check)
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            let first = publish(result)
            guard let following = await nextJob(copying: first) else { return }
            next = following
        }
    }

    /// bzip2: decodes `unit` into `slot`, as decoder `index` (``decodeBZip2(_:)``'s body for each unit, apart: a
    /// synchronous function's locals stay out of the decoder task's async frame, which in one function grew past the
    /// task allocator's first slab, a malloc per task).
    @unsafe @inline(never)
    func decodeBZip2Unit(
        _ unit: UnitJob, slot: Int, _ index: Int, _ mapped: UnsafeRawBufferPointer?, _ readBuffer: inout RawStorage?, _ decoder: inout BZip2BlockDecoder,
        _ check: inout RawStorage?
    ) -> UnitResult {
        var result = UnitResult(job: unit, slot: slot)
        var job = unit
        while true {
            do throws(Failure) {
                let input = try unsafe read(job, mapped: mapped, decoder: index, buffer: &readBuffer)
                do throws(BytesError) {
                    // Unsafe: the input, valid for the call (read above, or mapped).
                    let block = try unsafe decoder.decodeBlock(RawSpan(_unsafeBytes: input), atBit: job.bit)
                    // Unsafe: the slot (this task's own until it's published), its capacity.
                    let room = unsafe slots.buffer(slot, count: slotCapacity)
                    do throws(BytesError) {
                        // Its bytes as they are handed out, CRC checked (most blocks: a few MiB at most).
                        result.produced = try unsafe decoder.expand(block, into: room)
                        result.expanded = true
                    } catch .insufficientCapacity {
                        // Runs too long for the slot: its bytes before their run-length coding is undone (at
                        // most 900,000, in the slot's 4 MiB), the CRC checked a piece at a time, expanded where
                        // they're handed out.
                        let scratch = check ?? RawStorage(byteCount: 64 << 10)
                        check = scratch
                        // Unsafe: the task's own check buffer, and the slot.
                        try unsafe decoder.verify(block, scratch: UnsafeMutableRawBufferPointer(start: scratch.base, count: scratch.byteCount))
                        unsafe decoder.copyBlock(block, to: room.baseAddress!)
                        result.produced = block.length
                        result.expanded = false
                    }
                    result.blockLength = block.length
                    result.endBit = (job.offset << 3) + block.endBit
                    result.storedCRC = block.storedCRC
                    result.error = nil
                } catch {
                    result.error = error
                }
            } catch {
                result.readFailure = error
            }
            // Cut short at a false match: once more, as far as a block can reach.
            guard result.error != nil, job.extendable else { break }
            job.count = min(file.upperBound, job.offset + Self.bzip2Reach) - job.offset
            job.extendable = false
        }
        // As read: the waste budget counts a false match's bytes, extended or not.
        result.job = job
        return result
    }

    /// LZ4: each run of a frame's independent blocks decoded into the slot, its blocks' checksums checked (no codec:
    /// the blocks decode from the run's bytes alone).
    nonisolated(nonsending) func decodeLZ4() async {
        let index = takeDecoderIndex()
        // Unsafe: the stage's mapping, if it has one: valid while the engine's tasks run (its rule).
        let mapped = unsafe mappedInput()
        var readBuffer: RawStorage?
        guard var next = await nextJob(copying: nil) else { return }
        while true {
            let (slot, job) = next
            var result = UnitResult(job: job, slot: slot)
            let started = MonotonicClock.now
            if let failure = job.failure {
                result.error = failure
            } else if !job.inline {
                do throws(Failure) {
                    let input = try unsafe read(job, mapped: mapped, decoder: index, buffer: &readBuffer)
                    do throws(BytesError) {
                        // Unsafe: the input, valid for the call (read above, or mapped); the whole slot (its capacity at
                        // least the run's bound and the slack), this task's own until it's published.
                        result.produced = try unsafe LZ4FrameBlocks.decodeIndependent(
                            input, blockMaximum: job.blockMaximum, blockChecksums: job.blockChecksums, into: slots.buffer(slot, count: slotCapacity)
                        )
                    } catch .insufficientCapacity {
                        // Each block's bound is its exact worst case but for the stated content size's clamp
                        // (`lz4BlockBound`): only a frame decoding past that size overflows its run's slot.
                        result.error = .mismatch
                    } catch {
                        result.error = error
                    }
                } catch {
                    result.readFailure = error
                }
            }
            counters.busy.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
            let first = publish(result)
            guard let following = await nextJob(copying: first) else { return }
            next = following
        }
    }

    /// A free slot, then the next unit (`nil` once there are no more, or none are needed).
    ///
    /// - Parameter first: The unit this task's last publish took to copy (and any others assigned), copied first: before
    ///   waiting for a slot they may hold.
    nonisolated(nonsending) func nextJob(copying first: Copy?) async -> (slot: Int, job: UnitJob)? {
        if copiesInDecoders { await copyAssigned(first: first) }
        guard !Task.isCancelled, !finished.load(ordering: .relaxed), let slot = await slots.acquire() else { return nil }
        slotsHeld.add(1, ordering: .relaxed)
        // A closed queue still hands out what it holds: checked after.
        guard let job = await jobs.pop(), !finished.load(ordering: .relaxed) else {
            releaseSlot(slot)
            return nil
        }
        return (slot, job)
    }

    /// `job`'s bytes: in the mapping, or read into decoder `decoder`'s part of the read storage (or, for a unit larger
    /// than that, into `buffer`, made or grown to hold it).
    func read(_ job: UnitJob, mapped: UnsafeRawBufferPointer?, decoder: Int, buffer: inout RawStorage?) throws(Failure) -> UnsafeRawBufferPointer {
        if let mapped = unsafe mapped {
            // (Which other units the stage has been told of it knows: one that begins in the same stretch of the file asks for nothing.)
            var offset = job.offset
            while offset < job.offset + job.count { offset = stage.willRead(from: offset, to: file.upperBound) }
            // Unsafe: within the stream's mapping (the job's bytes are in the stream), valid while the engine runs.
            return unsafe UnsafeRawBufferPointer(rebasing: mapped[(job.offset - file.lowerBound)..<(job.offset - file.lowerBound + job.count)])
        }
        let base: UnsafeMutableRawPointer
        if job.count <= readCapacity, slots.extraByteCount > 0 {
            // Unsafe: the decoder's own `readCapacity` bytes of the slots' extra bytes, `readCapacity` for each decoder
            // (`decoder` below the decoder count).
            unsafe base = slots.extraBytes.baseAddress! + decoder * readCapacity
        } else {
            if buffer == nil || buffer!.byteCount < job.count { buffer = RawStorage(byteCount: max(readCapacity, job.count)) }
            unsafe base = buffer!.base
        }
        let started = MonotonicClock.now
        // Unsafe: `count` bytes of the task's own read buffer (at least that large: above).
        let destination = unsafe UnsafeMutableRawBufferPointer(start: base, count: job.count)
        try unsafe stage.read(at: job.offset, into: destination)
        counters.read.add(MonotonicClock.nanoseconds(since: started), ordering: .relaxed)
        return UnsafeRawBufferPointer(destination)
    }

    // MARK: Emitting

    /// xz blocks and Zstandard frames: the decoders copy the units out (``copyAssigned()``); the emitter reports a
    /// unit's failure after every block before it, decodes the frames too large for a slot (and the rest of a stream the
    /// walk couldn't read) in order, and ends the stream once every block is queued.
    nonisolated(nonsending) func emitUnits() async throws(Failure) {
        let capacity = pool.blockCapacity
        // Zstandard frames decoded here, in order: one decoder for all of them, made at the first.
        var inline: InlineDecoder?
        while true {
            switch await frontierStop() {
            case .stopped:
                throw Failure(.cancelled)
            case let .end(failure, end):
                if let failure {
                    try await awaitPublished(end / capacity)
                    throw failure
                }
                try await finishCopies(end: end)
                return
            case let .unit(result, offset):
                // Not copied from: the emitter's slot, free now.
                releaseSlot(result.slot)
                guard result.job.inline else {
                    if case .lzip = plan, result.readFailure == nil {
                        // A member that doesn't decode on its own: the rest of the file decoded here, in order, from its
                        // start, which gives decoding in order's answer (every member before it checked out exactly).
                        // Trailing bytes forged as a trailer walk to a member that spans the last real one and them:
                        // in order, they're trailing bytes (review 2026-12-12).
                        if inline == nil {
                            inline = InlineDecoder()
                            inlineDecodersMade.add(1, ordering: .relaxed)
                        }
                        await copyAssigned()
                        // No more units are needed.
                        finished.store(true, ordering: .relaxed)
                        var position = offset
                        do throws(Failure) {
                            try await streamInline(.lzip, from: result.job.offset, to: file.upperBound, inline!, &position)
                        } catch {
                            try await awaitPublished(position / capacity)
                            throw error
                        }
                        unitsDecodedInOrder.add(1, ordering: .relaxed)
                        try await finishCopies(end: position)
                        return
                    }
                    // The blocks before the unit's first are handed out, as decoding in order hands them out.
                    try await awaitPublished(offset / capacity)
                    if let failure = result.readFailure { throw failure }
                    throw Failure(.decoding(result.error ?? .invalidValue, block: offset / capacity, kind: .stream))
                }
                if inline == nil {
                    inline = InlineDecoder()
                    inlineDecodersMade.add(1, ordering: .relaxed)
                }
                // Every unit before it copied first: the assigned ones taken (their copiers then need no buffer past
                // the ones this frame takes, so the pool's order holds).
                await copyAssigned()
                var position = offset
                let format: DecompressionFormat = switch plan {
                case let .zstd(maximumWindowSize, sizeHint): .zstd(maximumWindowSize: maximumWindowSize, sizeHint: sizeHint)
                default: .lz4Frame
                }
                do throws(Failure) {
                    try await streamInline(format, from: result.job.offset, to: result.job.offset + result.job.count, inline!, &position)
                } catch {
                    // What it decoded before it failed is handed out, as decoding in order does.
                    try await awaitPublished(position / capacity)
                    throw error
                }
                unitsDecodedInOrder.add(1, ordering: .relaxed)
                consumedInput.store(result.job.offset + result.job.count - file.lowerBound, ordering: .relaxed)
                guard passInline(end: position) else { throw Failure(.decoding(.checksumMismatch, block: position / capacity, kind: .stream)) }
            }
        }
    }

    /// bzip2: copies `count` bytes into pool buffers from `cursor`, publishing each that fills.
    nonisolated(nonsending) func copyOut(_ source: UnsafeRawPointer, count: Int, _ cursor: inout Cursor) async throws(Failure) {
        var copied = 0
        while copied < count {
            let room = try await unsafe room(&cursor)
            let take = min(count - copied, room.count)
            // Unsafe: `take` bytes of the room (this emitter's buffer) from the source's `count` (the caller's rule).
            unsafe room.baseAddress!.copyMemory(from: source + copied, byteCount: take)
            copied += take
            try await advance(&cursor, by: take)
        }
    }

    /// The free part of the block being filled (a new pool buffer if none is).
    nonisolated(nonsending) func room(_ cursor: inout Cursor) async throws(Failure) -> UnsafeMutableRawBufferPointer {
        if cursor.buffer < 0 {
            guard let taken = await pool.acquire() else { throw Failure(.cancelled) }
            cursor.buffer = taken.detach()
            cursor.filled = 0
        }
        // Unsafe: the rest of the block's room in the emitter's pool buffer (the pool's memory, while the pool lives).
        return unsafe UnsafeMutableRawBufferPointer(start: pool.blockBase(cursor.buffer) + cursor.filled, count: pool.blockCapacity - cursor.filled)
    }

    /// Counts `count` bytes written into the block being filled, publishing it when it's full.
    nonisolated(nonsending) func advance(_ cursor: inout Cursor, by count: Int) async throws(Failure) {
        cursor.filled += count
        guard cursor.filled == pool.blockCapacity else { return }
        try await publishBlock(&cursor)
    }

    nonisolated(nonsending) func publishBlock(_ cursor: inout Cursor) async throws(Failure) {
        let block = Published(index: cursor.index, buffer: cursor.buffer, rawOffset: cursor.rawOffset, rawSize: cursor.filled)
        cursor.buffer = -1
        cursor.index += 1
        cursor.rawOffset += cursor.filled
        cursor.filled = 0
        guard await queue.push(block) else {
            // Stopped: the queue no longer takes blocks.
            pool.release(block.buffer)
            throw Failure(.cancelled)
        }
        observer?(.published(block: block.index))
    }

    /// The last block, if it has anything.
    nonisolated(nonsending) func finishOutput(_ cursor: inout Cursor) async throws(Failure) {
        guard cursor.buffer >= 0 else { return }
        if cursor.filled > 0 {
            try await publishBlock(&cursor)
        } else {
            pool.release(cursor.buffer)
            cursor.buffer = -1
        }
    }

    /// The emitter's streaming decoder, made for the first unit it decodes itself. A class, so a stream that has none
    /// (most) doesn't hold its 136 KiB in the emitter's async frame, a malloc of that size a stream.
    final class InlineDecoder {
        var chunks = ChunkedDecompressor()
    }

    /// Decodes the stage's bytes `start..<end` as `format` in order with the streaming decoder `decoder` (the emitter's,
    /// reused: its buffers and state kept), into the blocks from decoded offset `position` (moved past what it writes): a
    /// Zstandard frame too large for a slot, the rest of a stream the walk couldn't read as frames, or an lzip file from
    /// a member that didn't decode on its own. Failures name the block being filled.
    nonisolated(nonsending) func streamInline(
        _ format: DecompressionFormat, from start: Int, to end: Int, _ decoder: InlineDecoder, _ position: inout Int
    ) async throws(Failure) {
        let capacity = pool.blockCapacity
        decoder.chunks.stageInput()
        try rethrowing(as: { Failure(.decoding($0, block: position / capacity, kind: .stream)) }) { () throws(BytesError) in
            try decoder.chunks.start(format, decodedSize: nil)
        }
        var offset = start, told = start
        var target = 0
        let stage = stage
        while true {
            if Task.isCancelled || stopped.load(ordering: .relaxed) { throw Failure(.cancelled) }
            let step: ChunkedDecompressor.Step
            do throws(BytesError) {
                // Unsafe: the step holds a pointer into the decompressor's buffer `target`, read below before the next
                // call into that buffer.
                unsafe step = try decoder.chunks.nextChunk(into: target)
            } catch {
                throw Failure(.decoding(error, block: position / capacity, kind: .stream))
            }
            // Unsafe: the step's pointer, read in the `.chunk` case before the next call into buffer `target`.
            switch unsafe step {
            case .needsInput:
                var readFailure: Failure?
                do throws(BytesError) {
                    let added = try decoder.chunks.fillInput { room in
                        let count = min(room.byteCount, end - offset)
                        guard count > 0 else { return 0 }
                        if offset >= told { told = stage.willRead(from: offset, to: end) }
                        do throws(Failure) {
                            // Unsafe: `count` bytes of the room, written by the stage's read, within the closure.
                            try room.withUnsafeMutableBytes { bytes throws(Failure) in
                                try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(rebasing: bytes[0..<count]))
                            }
                        } catch {
                            readFailure = error
                            return 0
                        }
                        return count
                    }
                    offset += added
                } catch {
                    throw Failure(.decoding(error, block: position / capacity, kind: .stream))
                }
                if let readFailure { throw readFailure }
                consumedInput.store(offset - file.lowerBound, ordering: .relaxed)
            case let .chunk(bytes, finished):
                // Unsafe: the chunk, valid until the next call into buffer `target`, after this copy.
                guard await unsafe copyInCounted(bytes.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!, count: bytes.count, at: position) else {
                    throw Failure(.cancelled)
                }
                position += bytes.count
                if finished { return }
                target ^= 1
            }
        }
    }

    // MARK: bzip2's chain

    /// bzip2: the stream headers and end markers read here, each block the match where the one before it ended (or
    /// decoded here, past the waste budget or where no match was decoded), its bytes run-length decoded into pool
    /// buffers with its CRC checked, and each stream's combined CRC.
    nonisolated(nonsending) func emitBZip2(_ cursor: inout Cursor) async throws(Failure) {
        var chain = BZip2Chain(file: file)
        var position = file.lowerBound
        var first = true
        var candidate = 0
        // Bytes of false matches decoded: past the budget, the rest is decoded here, in order.
        var waste = 0
        let wasteBudget = wasteBudget
        var inOrder = false
        // A match taken from the ring that's past the block looked for: a later block's, or false.
        var lookahead: UnitResult?
        defer { if let lookahead { releaseSlot(lookahead.slot) } }
        func failed(_ error: BytesError, _ cursor: Cursor) -> Failure { Failure(.decoding(error, block: cursor.index, kind: .stream)) }
        streams: while true {
            // The stream's header, on a byte. (The first is checked when the source is made: the file is larger.)
            if file.upperBound - position < 4 {
                if first { throw failed(.insufficientData, cursor) }
                break streams
            }
            let level = try chain.level(stage, at: position)
            guard let level else {
                if first { throw failed(.invalidValue, cursor) }
                break streams // Trailing bytes that aren't a stream: ignored.
            }
            first = false
            var bit = (position + 4) << 3
            var combined: UInt32 = 0
            while true {
                guard bit + 48 <= file.upperBound << 3 else { throw failed(.insufficientData, cursor) }
                let magic = try chain.bits(stage, at: bit, count: 48)
                if magic == BZip2Chain.endMagic {
                    guard bit + 80 <= file.upperBound << 3 else { throw failed(.insufficientData, cursor) }
                    let stored = try UInt32(truncatingIfNeeded: chain.bits(stage, at: bit + 48, count: 32))
                    guard stored == combined else { throw failed(.checksumMismatch, cursor) }
                    position = (bit + 80 + 7) >> 3
                    consumedInput.store(position - file.lowerBound, ordering: .relaxed)
                    continue streams
                }
                guard magic == BZip2Chain.blockMagic else { throw failed(.invalidValue, cursor) }
                // The block at `bit`: the decoders' match there, or decoded here.
                var block: UnitResult?
                matches: while !inOrder {
                    let next: Next
                    if let held = lookahead.take() {
                        next = .result(held)
                    } else {
                        next = await result(for: candidate)
                        if case .result = next { candidate += 1 }
                    }
                    switch next {
                    case .stopped:
                        throw Failure(.cancelled)
                    case let .end(failure):
                        // No match left: a read that failed, or (never: the scan finds every magic) one missed.
                        if let failure { throw failure }
                        break matches
                    case let .result(result):
                        let at = (result.job.offset << 3) + result.job.bit
                        if at > bit {
                            // Not this block's (the scan missed none, so a block decoded here; never in practice).
                            lookahead = result
                            break matches
                        }
                        if at == bit {
                            block = result
                            break matches
                        }
                        // A false match, inside the block before.
                        waste += result.job.count
                        releaseSlot(result.slot)
                        if waste > wasteBudget {
                            // The rest in order, here: the producer and decoders stop (what they publish now is
                            // released at the end).
                            inOrder = true
                            finished.store(true, ordering: .relaxed)
                            jobs.close()
                            // Decoders waiting for a slot (all of them held by matches in the ring) end now, not when
                            // the emitter finishes.
                            slots.close()
                        }
                    }
                }
                // The block's length before its run-length coding is undone, and its bytes: as handed out (`count`), or
                // to expand (`length`).
                let length: Int, endBit: Int, storedCRC: UInt32, expanded: Int?
                let bytes: UnsafeRawPointer
                if let block {
                    do throws(Failure) {
                        if let failure = block.readFailure { throw failure }
                        if let error = block.error { throw failed(error, cursor) }
                    } catch {
                        releaseSlot(block.slot)
                        throw error
                    }
                    (length, endBit, storedCRC) = (block.blockLength, block.endBit, block.storedCRC)
                    expanded = block.expanded ? block.produced : nil
                    // Unsafe: the slot's address; the emitter's until it releases the slot, after the expansion.
                    unsafe bytes = UnsafeRawPointer(slotBase(block.slot))
                } else {
                    let decoded = try chain.decode(stage, at: bit, block: cursor.index)
                    unitsDecodedInOrder.add(1, ordering: .relaxed)
                    (length, endBit, storedCRC, expanded) = (decoded.length, decoded.endBit, decoded.storedCRC, nil)
                    // Unsafe: the chain's own block buffer, unchanged until its next decode, after the expansion.
                    unsafe bytes = UnsafeRawPointer(chain.block.base)
                }
                do throws(Failure) {
                    guard length <= level * 100_000 else { throw failed(.invalidValue, cursor) }
                    // Its CRC was checked where it was decoded: nothing of a damaged block is handed out.
                    if let expanded {
                        // Unsafe: the slot's bytes, the emitter's until it releases the slot (below).
                        try await unsafe copyOut(bytes, count: expanded, &cursor)
                    }
                    var expander = BZip2RunExpander()
                    while expanded == nil, !expander.isDone(length) {
                        let room = try await unsafe room(&cursor)
                        let written: Int
                        do throws(BytesError) {
                            // Unsafe: the block's `length` bytes (its slot, or the chain's own buffer, which the emitter
                            // holds), and the room in its pool buffer.
                            written = try unsafe expander.expand(bytes, length: length, into: room, checksum: false)
                        } catch {
                            throw failed(error, cursor)
                        }
                        try await advance(&cursor, by: written)
                    }
                } catch {
                    if let block { releaseSlot(block.slot) }
                    throw error
                }
                if let block { releaseSlot(block.slot) }
                combined = combined.rotatedLeft(by: 1) ^ storedCRC
                bit = endBit
                consumedInput.store((bit >> 3) - file.lowerBound, ordering: .relaxed)
            }
        }
    }

    /// What the emitter reads of a bzip2 stream itself: stream headers, magics and end markers, and blocks it decodes
    /// in order (past the waste budget). The buffers and decoder for those blocks are made by the first one: a regular
    /// stream has none, and they were 8 mallocs and about 11 MB made per stream (the decoder's 8 MB workspace).
    struct BZip2Chain: ~Copyable {
        static var blockMagic: UInt64 { 0x3141_5926_5359 }
        static var endMagic: UInt64 { 0x1772_4538_5090 }

        /// A block's compressed bytes, its bytes decoded (before its run-length coding is undone), the CRC's scratch,
        /// and the decoder.
        final class InOrder {
            let input = RawStorage(byteCount: ParallelStreamSource.bzip2Reach)
            let block = RawStorage(byteCount: 1 << 20)
            let check = RawStorage(byteCount: 64 << 10)
            var decoder = BZip2BlockDecoder()
        }

        let file: Range<Int>
        let small = RawStorage(byteCount: 16, alignment: RawStorage.small)
        private var inOrder: InOrder?

        init(file: Range<Int>) {
            self.file = file
        }

        /// The last block ``decode(_:at:block:)`` decoded (its bytes before the run-length coding is undone).
        var block: RawStorage {
            guard let inOrder else { preconditionFailure("bzip2's chain read before a block was decoded in order") }
            return inOrder.block
        }

        struct Decoded {
            var length: Int
            var endBit: Int
            var storedCRC: UInt32
        }

        /// The 8 bytes at `offset`, big-endian (zeros past the stream's end).
        func window(_ stage: Stage, at offset: Int) throws(Failure) -> UInt64 {
            let count = max(0, min(8, file.upperBound - offset))
            // Unsafe: the small storage's 16 bytes, this emitter's own: zeroed, then `count` (at most 8) read into them.
            unsafe small.base.initializeMemory(as: UInt8.self, repeating: 0, count: 16)
            if count > 0 {
                try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(start: small.base, count: count))
            }
            return UInt64(bigEndian: unsafe small.base.load(as: UInt64.self))
        }

        /// The level of the stream header (`BZh1` through `BZh9`) at `position`, or `nil` if there's none.
        func level(_ stage: Stage, at position: Int) throws(Failure) -> Int? {
            let header = try window(stage, at: position) >> 32
            guard header >> 8 == 0x425A68, header & 0xFF >= 0x31, header & 0xFF <= 0x39 else { return nil }
            return Int(header & 0xFF) - 0x30
        }

        /// `count` (1 through 56) bits at bit `bit` of the stage's input.
        func bits(_ stage: Stage, at bit: Int, count: Int) throws(Failure) -> UInt64 {
            try (window(stage, at: bit >> 3) << UInt64(bit & 7)) >> UInt64(64 - count)
        }

        /// Decodes the block at bit `bit` into ``block``.
        mutating func decode(_ stage: Stage, at bit: Int, block index: Int) throws(Failure) -> Decoded {
            let offset = bit >> 3
            let count = min(file.upperBound, offset + ParallelStreamSource.bzip2Reach) - offset
            let parts = inOrder ?? InOrder()
            inOrder = parts
            // A local, so the span below borrows it for the whole block.
            let input = parts.input
            // Unsafe: `count` bytes (at most its size) of the chain's own input storage.
            try unsafe stage.read(at: offset, into: UnsafeMutableRawBufferPointer(start: input.base, count: count))
            do throws(BytesError) {
                let decoded = try parts.decoder.decodeBlock(input.bytes(0..<count), atBit: bit & 7)
                // Unsafe: the chain's own check buffer.
                try unsafe parts.decoder.verify(decoded, scratch: UnsafeMutableRawBufferPointer(start: parts.check.base, count: parts.check.byteCount))
                // Unsafe: the chain's block storage holds 1 MiB, more than a block's 900,000 bytes.
                unsafe parts.decoder.copyBlock(decoded, to: parts.block.base)
                return Decoded(length: decoded.length, endBit: (offset << 3) + decoded.endBit, storedCRC: decoded.storedCRC)
            } catch {
                throw Failure(.decoding(error, block: index, kind: .stream))
            }
        }
    }
}
