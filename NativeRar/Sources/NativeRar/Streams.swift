internal import Bytes
internal import BytesAsync
internal import Disk
internal import Synchronization

// Decoding solid streams (and large files) apart from the writers: a stream worker decodes a stream's files in turn
// into chunk buffers, and each file's writer reads the chunks it overlaps as they arrive (Native7z's segments, a stream
// a segment: RAR5 has no points to split one at).
//
// - A stream's output is its files' data end to end, at their declared sizes, cut into chunks of the pool's
//   `bufferSize` (BytesAsync's `AsyncSegmentBufferPool`; the last shorter), each in a pool buffer, published in the
//   stream's `StreamTable` for the files that overlap it, and given back when the last of them has written its part.
// - Memory is bounded by the pool: a stream reserves its buffers before it decodes (up to `maximumReservation`
//   chunks), in stream order, and cycles them; the earliest stream not written always has its buffers, and its files
//   come first in the writers' queue: there's always progress.
// - A file whose data ends before its declared size is written as far as it goes (`fileEnded`): the stream goes on
//   (its window is right), the chunks wholly in the rest of its place skipped. A decoding error fails the file and every
//   later one (`streamFailed`), and every chunk after the current one.

/// One stream's chunks: which are decoded, which buffer holds each, and which of its files still need each one.
///
/// Chunk `k` is the stream's output from `k * chunkSize`: boundaries are arithmetic, and per-chunk state exists only for
/// the chunks published and still needed (at most the stream's reservation), so a table costs its files, not the
/// sizes they claim. Chunks are resolved in order: published, or skipped (wholly in a short file's missing part), or
/// failed from some chunk on.
final class StreamTable: Sendable {
    /// The most chunks one stream holds at once: the pool's `maximumReservation` is at most this, and a segment uses at
    /// most its reservation at once, so a table's live chunks (and the buffers one release frees) fit inline.
    static let maximumLiveChunks = 16

    /// The stream's number in the pool (its order among the streams decoded by workers).
    let segment: Int
    /// Its files (entry indices), in stream order.
    let files: [Int]
    /// Where each file starts in the stream's output, and the end.
    let fileStarts: [Int]
    let chunkSize: Int
    let chunkCount: Int
    /// The decoder memory decoding the stream takes (its share of the workers' `AsyncOrderedByteBudget`).
    let window: Int
    /// The PPMd model `window` includes (its first block's, peeked), the decoder's limit for the stream; and whether
    /// RAR 1.5–4.x's decoder decodes it (the only one with PPMd).
    let ppmdModel: Int
    let rar4: Bool
    /// Whether a PPMd model past the share defers the rest of the stream to a second pass (``deferStream(from:)``):
    /// a first pass's RAR 1.5–4.x streams. A second pass's decode with the largest model, so they never defer.
    let deferrable: Bool
    let pool: AsyncSegmentBufferPool
    private let probe: ExtractionProbe?
    private let state: Mutex<State>

    struct Waiter: ~Copyable {
        let chunk: Int
        let continuation: Continuation<Void, Never>
    }

    struct Live {
        var chunk: Int
        var buffer: Int32
        var users: Int
    }

    struct State: ~Copyable {
        /// Chunks before this are resolved (published, given back, or skipped).
        var frontier = 0
        /// The published chunks some file still needs, and their buffers.
        var live: [Live] = []
        /// Chunks from this one on won't come (`Int.max`: none), and why.
        var failedFrom = Int.max
        var failure = RarError.cancelled
        /// Per file: the first chunk it hasn't given back (`Int.max`: it's done with the stream).
        var nextRelease: [Int]
        /// Files not done yet: when none are left, the stream needn't be decoded further.
        var liveFiles: Int
        /// The stream's failure from a file on.
        var failedFromFile = Int.max
        var streamFailure = RarError.cancelled
        /// The stream was deferred from this file on (`Int.max`: it wasn't): those files are written in a second pass.
        var deferredFromFile = Int.max
        /// The second pass's wait for every file to be released (``waitUntilReleased()``).
        var releasedWaiter: Continuation<Void, Never>?
        /// Files whose data ended before their size: how much there is.
        var produced: [Int: Int] = [:]
        /// Files the decoder took past their size: what it produced past it, for their checksums.
        var overruns: [Int: Overrun] = [:]
        var waiters = WaiterQueue<Waiter>(capacity: 8)
    }

    enum Chunk {
        case buffer(Int32)
        /// Resolved, and not kept: no file still reading it needed it (an empty file's chunk, one in a short file's
        /// missing part).
        case passed
        case failed(RarError)
    }

    init(
        segment: Int, files: [Int], sizes: [Int], chunkSize: Int, window: Int, ppmdModel: Int, rar4: Bool, deferrable: Bool,
        pool: AsyncSegmentBufferPool, probe: ExtractionProbe? = nil
    ) {
        self.probe = probe
        self.ppmdModel = ppmdModel
        self.rar4 = rar4
        self.deferrable = deferrable
        self.segment = segment
        self.files = files
        self.chunkSize = chunkSize
        self.window = window
        self.pool = pool
        var fileStarts = [Int]()
        fileStarts.reserveCapacity(files.count + 1)
        var offset = 0
        for size in sizes {
            fileStarts.append(offset)
            offset += size
        }
        fileStarts.append(offset)
        self.fileStarts = fileStarts
        // At least one chunk (an empty stream's files still wait for it).
        chunkCount = max(1, offset / chunkSize + (offset % chunkSize == 0 ? 0 : 1))
        var nextRelease = [Int](repeating: 0, count: files.count)
        for file in files.indices {
            nextRelease[file] = min(fileStarts[file] / chunkSize, chunkCount - 1)
        }
        var initial = State(nextRelease: nextRelease, liveFiles: files.count)
        initial.live.reserveCapacity(min(chunkCount, Self.maximumLiveChunks))
        state = Mutex(initial)
    }

    /// Where chunk `index` starts in the stream's output (`chunkCount`: the end).
    func chunkStart(_ index: Int) -> Int {
        min(index * chunkSize, fileStarts[files.count])
    }

    /// The chunk holding stream offset `offset` (the last, for the end).
    func chunk(containing offset: Int) -> Int {
        min(offset / chunkSize, chunkCount - 1)
    }

    /// The memory the table's arrays hold (their capacities, not their counts): its files, their starts, what each has
    /// given back, its live chunks, the short files' ends, and its waiter queue (8 slots; more only while writers wait).
    var footprint: Int {
        let words = MemoryLayout<Int>.stride
        let fixed = files.capacity * words + fileStarts.capacity * words
        return fixed + state.withLock { state in
            state.nextRelease.capacity * words + state.live.capacity * MemoryLayout<Live>.stride
                + state.produced.capacity * 2 * words + 8 * MemoryLayout<Waiter?>.stride
        }
    }

    // MARK: The worker's side

    /// Whether every file is done (written, skipped, failed, or dropped by Disk): nothing more needs decoding.
    var isAbandoned: Bool {
        state.withLock { $0.liveFiles == 0 }
    }

    /// Chunk `index` is decoded into `buffer`: wakes the writers waiting for it (or gives the buffer back, if no file
    /// needs it now).
    func publish(_ index: Int, buffer: Int32) {
        let start = chunkStart(index), end = chunkStart(index + 1)
        var unused = false
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            // The files that overlap the chunk and still need it.
            var users = 0
            var file = Self.file(containing: start, in: fileStarts)
            while file < files.count, fileStarts[file] < end || (fileStarts[file] == start && start == end) {
                if fileStarts[file + 1] > fileStarts[file], fileStarts[file + 1] > start, state.nextRelease[file] <= index {
                    users += 1
                }
                file += 1
            }
            state.frontier = max(state.frontier, index + 1)
            if users == 0 {
                unused = true
            } else {
                state.live.append(Live(chunk: index, buffer: buffer, users: users))
            }
            return state.waiters.removeAll { $0.chunk <= index }
        }
        if unused { pool.release(buffer, segment: segment) }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks before `index` that weren't published won't be: no file reads them (they're wholly in a short file's
    /// missing part).
    func skip(to index: Int) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            state.frontier = max(state.frontier, index)
            return state.waiters.removeAll { $0.chunk < index }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks from `index` on won't come: `error` for the writers that need them.
    func fail(from index: Int, _ error: RarError) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            if index < state.failedFrom {
                state.failedFrom = index
                state.failure = error
            }
            return state.waiters.removeAll { $0.chunk >= index }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// The stream broke at file `file`: it and every later file fail with `error`.
    func streamFailed(from file: Int, _ error: RarError) {
        state.withLock { state in
            if file < state.failedFromFile {
                state.failedFromFile = file
                state.streamFailure = error
            }
        }
    }

    /// The stream needs a larger PPMd model than it could take at file `file`: it and every later file are written in a
    /// second pass (their writers throw Disk's `deferred`, and Disk parks them). Called before the current chunk is
    /// published (the files before `file` are written from it), and followed by `fail(from:)` past it.
    func deferStream(from file: Int) {
        state.withLock { state in
            if file < state.deferredFromFile { state.deferredFromFile = file }
        }
    }

    /// The file the stream was deferred from, or `nil`.
    var deferredFrom: Int? {
        state.withLock { $0.deferredFromFile == .max ? nil : $0.deferredFromFile }
    }

    /// Whether file `file` is deferred to the second pass.
    func isDeferred(_ file: Int) -> Bool {
        state.withLock { file >= $0.deferredFromFile }
    }

    /// Waits until every file is released (``releaseAll(file:)``): written, deferred and parked, skipped, failed, or
    /// dropped. One waiter (the second pass's planner). Every file is released once planning has ended and the stream's
    /// worker is done: its chunks are published or failed, and Disk's writers take every queued job (skipping them
    /// once the extraction stops), so this ends, cancelled or not.
    func waitUntilReleased() async {
        await BytesAsync.wait(in: state) { state, continuation -> Void? in
            if state.liveFiles == 0 { return () }
            state.releasedWaiter = continuation.take()
            return nil
        }
    }

    /// File `file`'s data ended after `produced` bytes, before its size: its writer stops there. Called before the
    /// chunk where it ends is published.
    func fileEnded(_ file: Int, produced: Int) {
        state.withLock { state in
            if state.produced[file] == nil { state.produced[file] = produced }
        }
    }

    /// File `file`'s decoder output went past its size: `overrun`, which its checksum covers. Called before the chunk
    /// where the file ends is published.
    func fileOverran(_ file: Int, _ overrun: Overrun) {
        state.withLock { $0.overruns[file] = overrun }
    }

    // MARK: The writers' side

    /// Waits for chunk `index`.
    func wait(for index: Int) async -> Chunk {
        while true {
            var steps = 0
            let ready: Chunk? = state.withLock { state in Self.ready(&state, index, steps: &steps) }
            probe?.looked(steps)
            if let ready { return ready }
            await BytesAsync.wait(in: state) { state, continuation -> Void? in
                var steps = 0
                if Self.ready(&state, index, steps: &steps) != nil { return () }
                state.waiters.append(Waiter(chunk: index, continuation: continuation.take()!))
                return nil
            }
        }
    }

    /// Chunk `index`'s state, without scanning anything that grows with the stream: its buffer if it's live, a failure
    /// if it won't come, passed if it was resolved without being kept, else `nil` (not decoded yet).
    private static func ready(_ state: inout State, _ index: Int, steps: inout Int) -> Chunk? {
        for live in state.live {
            steps += 1
            guard live.chunk == index else { continue }
            return .buffer(live.buffer)
        }
        if index >= state.failedFrom { return .failed(state.failure) }
        if index < state.frontier { return .passed }
        return nil
    }

    /// Where file `file`'s data ends in the stream: its end, or sooner if it ended short (known once the chunk where it
    /// ends is published).
    func dataEnd(of file: Int) -> Int {
        let produced = state.withLock { $0.produced[file] }
        return produced.map { fileStarts[file] + $0 } ?? fileStarts[file + 1]
    }

    /// What the decoder produced past file `file`'s size (known once the chunk where it ends is published), taken once.
    func overrun(of file: Int) -> Overrun {
        state.withLock { $0.overruns.removeValue(forKey: file) } ?? Overrun()
    }

    /// The stream's failure from a file at or before `file`, and that file (its place in the stream), or `nil`.
    func failure(of file: Int) -> (error: RarError, file: Int)? {
        state.withLock { state in
            file >= state.failedFromFile ? (state.streamFailure, state.failedFromFile) : nil
        }
    }

    /// File `file` has written its part of chunk `index` (and of every chunk before it).
    func release(file: Int, through index: Int) {
        // Only the chunks it overlaps counted it (none, for an empty file).
        let start = fileStarts[file], end = fileStarts[file + 1]
        let last = start < end ? min(index, chunk(containing: end - 1)) : -1
        let freed: Freed = state.withLock { state in
            let first = state.nextRelease[file]
            guard first <= index, first != .max else { return Freed() }
            state.nextRelease[file] = index + 1
            return first <= last ? Self.drop(&state, file: file, chunks: first...last) : Freed()
        }
        for slot in 0..<freed.count {
            pool.release(freed.buffers[slot], segment: segment)
        }
    }

    /// File `file` is done (written, skipped, failed, or dropped): its chunks not given back yet go back, and it no longer
    /// keeps the stream going. Done once; later calls do nothing.
    func releaseAll(file: Int) {
        let start = fileStarts[file], end = fileStarts[file + 1]
        let last = start < end ? chunk(containing: end - 1) : -1
        var released: Continuation<Void, Never>?
        let freed: Freed = state.withLock { state in
            let first = state.nextRelease[file]
            guard first != .max else { return Freed() }
            state.nextRelease[file] = .max
            state.liveFiles -= 1
            if state.liveFiles == 0 { released = state.releasedWaiter.take() }
            return first <= last ? Self.drop(&state, file: file, chunks: first...last) : Freed()
        }
        for slot in 0..<freed.count {
            pool.release(freed.buffers[slot], segment: segment)
        }
        released?.resume()
    }

    /// The buffers one release frees, inline (at most a table's live chunks, ``maximumLiveChunks``).
    struct Freed {
        var buffers = InlineArray<16, Int32>(repeating: -1)
        var count = 0
    }

    /// The live chunks in `chunks` lose a user; the buffers of those that lose their last.
    private static func drop(_ state: inout State, file: Int, chunks: ClosedRange<Int>) -> Freed {
        var freed = Freed()
        var index = 0
        while index < state.live.count {
            if chunks.contains(state.live[index].chunk) {
                state.live[index].users -= 1
                if state.live[index].users == 0 {
                    freed.buffers[freed.count] = state.live[index].buffer
                    freed.count += 1
                    state.live.remove(at: index)
                    continue
                }
            }
            index += 1
        }
        return freed
    }

    /// The file whose data holds `offset` (the first of several starting there), by binary search.
    private static func file(containing offset: Int, in starts: [Int]) -> Int {
        var low = 0, high = starts.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        // Back to the first file starting there (empty files before a non-empty one at the same offset).
        while low > 0, starts[low - 1] == starts[low], starts[low] == offset {
            low -= 1
        }
        return max(low, 0)
    }
}

/// What an extraction or verification did inside, for tests: bytes decoded, the most decoder memory granted at once,
/// and the stream tables' memory.
package final class ExtractionProbe: Sendable {
    private let state = Mutex((decoded: 0, replayed: 0, largestHeld: 0, tables: 0, lookups: 0, lookupSteps: 0))

    package init() {}

    /// Bytes the decoders produced (a file's bytes past its size, and drained files', included).
    package var decodedBytes: Int { state.withLock { $0.decoded } }
    /// Bytes decoded again to where a stream was, after it took a larger PPMd model (not in ``decodedBytes``).
    package var replayedBytes: Int { state.withLock { $0.replayed } }
    /// The most decoder memory granted at once by one of the run's budgets: the stream workers'
    /// (``RarExtractionOptions/decoderMemory``, in stream order) or the writers' own for files of unknown size.
    package var largestDecoderMemory: Int { state.withLock { $0.largestHeld } }
    /// The stream tables' memory, together.
    package var tableBytes: Int { state.withLock { $0.tables } }
    /// How many times writers looked a chunk up, and the steps those lookups took together (live chunks scanned).
    package var lookups: (count: Int, steps: Int) { state.withLock { ($0.lookups, $0.lookupSteps) } }

    func decoded(_ count: Int) {
        state.withLock { $0.decoded += count }
    }

    func replayed(_ count: Int) {
        state.withLock { $0.replayed += count }
    }

    /// A budget's most held (its `largestHeld`), noted once its run ends: the probe keeps the largest.
    func held(_ bytes: Int) {
        state.withLock { $0.largestHeld = max($0.largestHeld, bytes) }
    }

    func tables(_ bytes: Int) {
        state.withLock { $0.tables += bytes }
    }

    func looked(_ steps: Int) {
        state.withLock { state in
            state.lookups += 1
            state.lookupSteps += steps
        }
    }
}
