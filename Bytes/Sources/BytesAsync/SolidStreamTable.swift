import Bytes
import Synchronization

// One stream that holds many files, decoded once from start to end by a worker and written by others: the worker fills
// chunks from an ``AsyncSegmentBufferPool``, and each file's writer takes the chunks its file overlaps as they arrive. The
// table says which chunks are there and which files still need each one, so a chunk's buffer goes back when the last of them
// is done with it. (Cabinets' folders; NativeRar's solid streams and Native7z's folders have tables of their own, with what
// their formats add.)

/// The chunks of one stream of files: which are decoded, which buffer holds each, and which files still need it.
///
/// Files are byte ranges of the stream, in any arrangement a table of contents can state: end to end, with gaps, or
/// over one another (as far as ``SolidStreamTable/passes(of:chunkSize:reservation:maximumPasses:)`` allows in one table).
///
/// ```swift
/// // The worker (its segment's turn, its buffers, its memory, then a chunk at a time):
/// await table.decode(within: budget, bytes: window, stopped: .cancelled) { output throws(ArchiveError) in
///     try decoder.read(into: &output)                      // Fills it.
/// }
/// // A file's writer:
/// var chunk = table.chunk(containing: range.lowerBound)
/// while … {
///     switch await table.wait(for: chunk, file: file) {
///     case let .buffer(buffer): write(table.bytes(of: file, in: chunk, buffer)); table.release(file, through: chunk)
///     case let .failed(error): throw error
///     }
/// }
/// // Whatever became of the file, once:
/// table.releaseAll(file)
/// ```
///
/// **Memory and progress.** A stream holds at most its reservation of the pool's buffers. Progress needs the writers to take
/// files in the table's order (and tables in their segments' order): then the first unfinished file never waits behind chunks
/// held for files after it.
///
/// Per-chunk state exists only for chunks decoded and still needed, so a table costs its files, not the sizes they claim.
public final class SolidStreamTable<Failure: Error>: Sendable {
    /// The most chunks one table holds at once: the pool's `maximumReservation` may be at most this.
    package static var maximumLiveChunks: Int { 16 }

    /// The stream's segment in the pool.
    let segment: Int
    /// Where each file is in the stream, by where they start.
    public let files: [Range<Int>]
    /// The pool's buffer size: chunk `k` is the stream from `k * chunkSize`.
    let chunkSize: Int
    /// The chunks up to the last file's end.
    let chunkCount: Int
    private let end: Int
    private let pool: AsyncSegmentBufferPool
    private let state: Mutex<State>

    private struct Live {
        var chunk: Int
        var buffer: Int32
        var users: Int
    }

    private struct State: ~Copyable {
        /// Chunks before this one are decoded.
        var frontier = 0
        /// The chunks some file still needs.
        var live: [Live] = []
        /// Where the stream broke (`Int.max`: it hasn't), and why: files that end by then are whole.
        var failedAt = Int.max
        var failure: Failure?
        /// Per file: the first chunk it hasn't given back (`Int.max`: it's done).
        var next: [Int]
        /// Files not done: when none are left, nothing more needs decoding.
        var unfinished: Int
        /// Files before this one end before the frontier.
        var passed = 0
        var waiters = WaiterQueue<KeyedWaiter<Void>>(capacity: 8)
    }

    /// A chunk as a file's writer gets it.
    public enum Chunk {
        /// The buffer that holds it, the file's until it's released.
        case buffer(Int32)
        /// The stream broke before the end of the file's part of it.
        case failed(Failure)
    }

    /// Creates the table of a stream none of which is decoded.
    ///
    /// - Parameters:
    ///   - segment: The stream's segment in `pool`: streams decode, and their files must be written, in segments' order.
    ///   - files: Where each file is, ordered by lower bound, from 0 on. Empty ranges need no chunk.
    ///   - pool: Where the chunks' buffers come from.
    /// - Precondition: `files` is ordered, and the pool reserves at most ``maximumLiveChunks`` buffers a segment.
    public init(segment: Int, files: [Range<Int>], pool: AsyncSegmentBufferPool) {
        precondition(pool.maximumReservation <= Self.maximumLiveChunks, "A reservation past a table's live chunks")
        self.segment = segment
        self.files = files
        self.pool = pool
        chunkSize = pool.bufferSize
        var end = 0, last = 0
        for file in files {
            precondition(file.lowerBound >= last, "Files out of order")
            last = file.lowerBound
            end = max(end, file.upperBound)
        }
        self.end = end
        chunkCount = end / chunkSize + (end % chunkSize == 0 ? 0 : 1)
        let size = chunkSize
        var initial = State(next: files.map { $0.isEmpty ? .max : $0.lowerBound / size }, unfinished: files.count { !$0.isEmpty })
        initial.live.reserveCapacity(min(chunkCount, Self.maximumLiveChunks))
        state = Mutex(initial)
    }

    /// The stream's bytes chunk `index` holds.
    func range(of index: Int) -> Range<Int> {
        (index * chunkSize)..<min((index + 1) * chunkSize, end)
    }

    /// The chunk holding stream offset `offset`.
    public func chunk(containing offset: Int) -> Int {
        offset / chunkSize
    }

    // MARK: The worker's side

    /// Whether every file is done: nothing more needs decoding.
    var isAbandoned: Bool {
        state.withLock { $0.unfinished == 0 }
    }

    /// Decodes the stream: waits for the segment's turn at the pool, then at `budget`, and fills chunk after chunk with
    /// `fill`, stopping when no file needs more. Every file's writer gets its chunks or a failure, whatever happens here.
    ///
    /// - Parameters:
    ///   - budget: The workers' decoder memory, granted in segments' order.
    ///   - bytes: The share of it this stream's decoder takes.
    ///   - stopped: The failure files get when the task is cancelled, or the pool or budget closed.
    ///   - fill: Fills all of its output's free capacity with the stream's next bytes. When it throws, what it wrote before
    ///     that counts: files ending there are whole.
    public nonisolated(nonsending) func decode(
        within budget: AsyncOrderedByteBudget, bytes: Int, stopped: Failure, _ fill: (inout OutputRawSpan) throws(Failure) -> Void
    ) async {
        guard chunkCount > 0, !isAbandoned else {
            // Its turn must still pass, or later segments wait for it.
            if await pool.reserve(segment, count: 1) { pool.finish(segment) }
            budget.pass(segment)
            return
        }
        guard await pool.reserve(segment, count: min(chunkCount, pool.maximumReservation)) else {
            budget.pass(segment)
            return fail(at: 0, stopped)
        }
        defer { pool.finish(segment) }
        guard await budget.acquire(segment, bytes: bytes) else { return fail(at: 0, stopped) }
        defer { budget.release(bytes) }
        for index in 0..<chunkCount {
            let range = range(of: index)
            if isAbandoned { return }
            guard !Task.isCancelled, let buffer = await pool.acquire(segment) else { return fail(at: range.lowerBound, stopped) }
            let storage = pool.storage(buffer)
            storage.reuse(range.count)
            var failure: Failure?
            // Unsafe: writes the buffer. Safe: this worker's alone from `acquire` until it's published.
            let count = unsafe storage.withOutputRawSpan(overwriting: 0..<range.count) { output in
                do throws(Failure) {
                    try fill(&output)
                } catch {
                    failure = error
                }
                return output.byteCount
            }
            if let failure { fail(at: range.lowerBound + count, failure) }
            precondition(failure != nil || count == range.count, "A chunk left unfilled")
            publish(index, buffer: buffer)
            if failure != nil { return }
        }
    }

    /// The stream breaks at `offset`: files with bytes past it fail with `error`.
    private func fail(at offset: Int, _ error: Failure) {
        let size = chunkSize
        let woken: WaiterQueue<KeyedWaiter<Void>> = state.withLock { state in
            if offset < state.failedAt {
                state.failedAt = offset
                state.failure = error
            }
            // Those whose chunk won't come; the chunk the break is in is published next.
            return state.waiters.removeAll { $0.key * size >= offset }
        }
        woken.resumeAll()
    }

    private func publish(_ index: Int, buffer: Int32) {
        let range = range(of: index)
        var unused = false
        let woken: WaiterQueue<KeyedWaiter<Void>> = state.withLock { state in
            while state.passed < files.count, files[state.passed].upperBound <= range.lowerBound {
                state.passed += 1
            }
            var users = 0, file = state.passed
            while file < files.count, files[file].lowerBound < range.upperBound {
                if files[file].upperBound > range.lowerBound, state.next[file] <= index { users += 1 }
                file += 1
            }
            state.frontier = index + 1
            if users > 0 { state.live.append(Live(chunk: index, buffer: buffer, users: users)) } else { unused = true }
            return state.waiters.removeAll { $0.key == index }
        }
        if unused { pool.release(buffer, segment: segment) }
        woken.resumeAll()
    }

    // MARK: The writers' side

    /// Waits until chunk `index` is decoded, for `file`, which must overlap it and not have released it.
    public nonisolated(nonsending) func wait(for index: Int, file: Int) async -> Chunk {
        let needed = min(files[file].upperBound, range(of: index).upperBound)
        return await BytesAsync.wait(in: state) { state, _ in
            if needed > state.failedAt, let failure = state.failure { return .failed(failure) }
            for live in state.live where live.chunk == index {
                return .buffer(live.buffer)
            }
            return nil
        } park: { state, continuation in
            state.waiters.append(KeyedWaiter(key: index, continuation: continuation))
        }
    }

    /// `file`'s part of chunk `index`, in the buffer ``wait(for:file:)`` gave: valid until the file releases the chunk.
    @_lifetime(borrow self)
    public func bytes(of file: Int, in index: Int, _ buffer: Int32) -> RawSpan {
        let range = range(of: index), part = files[file].clamped(to: range)
        // Unsafe: the span's lifetime is set by hand to a borrow of this table. Safe: the pool keeps its buffers for its life, and
        // the table keeps the pool; the buffer isn't written again until the file releases the chunk (the caller's rule).
        let span = pool.storage(buffer).bytes((part.lowerBound - range.lowerBound)..<(part.upperBound - range.lowerBound))
        return unsafe _overrideLifetime(span, borrowing: self)
    }

    /// `file` is done with chunk `index` and every chunk before it.
    public func release(_ file: Int, through index: Int) {
        release(file, before: index + 1, finishes: false)
    }

    /// `file` is done: written, skipped, failed, or dropped. Its chunks go back, and the stream no longer decodes for it. Later
    /// calls do nothing.
    public func releaseAll(_ file: Int) {
        release(file, before: .max, finishes: true)
    }

    private func release(_ file: Int, before limit: Int, finishes: Bool) {
        var freed = InlineArray<16, Int32>(repeating: -1), count = 0
        state.withLock { state in
            let first = state.next[file]
            guard first < limit else { return }
            state.next[file] = finishes ? .max : limit
            if finishes { state.unfinished -= 1 }
            let last = (files[file].upperBound - 1) / chunkSize
            var place = 0
            while place < state.live.count {
                let chunk = state.live[place].chunk
                if chunk >= first, chunk < limit, chunk <= last {
                    state.live[place].users -= 1
                    if state.live[place].users == 0 {
                        freed[count] = state.live[place].buffer
                        count += 1
                        state.live.remove(at: place)
                        continue
                    }
                }
                place += 1
            }
        }
        for slot in 0..<count {
            pool.release(freed[slot], segment: segment)
        }
    }

    // MARK: Arranging files

    /// Divides files over one stream into tables: each pass's files in order of where they start, and the files left over when
    /// `maximumPasses` aren't enough.
    ///
    /// Files that don't overlap share a pass, whatever the gaps; so do files over one another while together they span at most
    /// `reservation` chunks, which the stream can hold at once. A larger file over another goes to a later pass, which
    /// decodes the stream again: otherwise its writer could need the first chunks while every buffer holds later ones, or a
    /// writer not yet free could keep them all. An archive that puts files over one another that way was made to
    /// (identical files are stored so, and small ones cost no pass), so passes have a limit.
    ///
    /// - Parameters:
    ///   - ranges: Every file's range, in any order. Empty ones are in no pass.
    ///   - chunkSize: The pool's buffer size.
    ///   - reservation: The most buffers a stream reserves.
    ///   - maximumPasses: The most tables.
    /// - Returns: The passes, as indices of `ranges`, and the indices left over.
    public static func passes(
        of ranges: [Range<Int>], chunkSize: Int, reservation: Int, maximumPasses: Int = 16
    ) -> (passes: [[Int]], excess: [Int]) {
        var order = ranges.indices.filter { !ranges[$0].isEmpty }
        // In order already, in almost every archive.
        if !zip(order, order.dropFirst()).allSatisfy({ ranges[$0].lowerBound <= ranges[$1].lowerBound }) {
            order.sort { (ranges[$0].lowerBound, $0) < (ranges[$1].lowerBound, $1) }
        }
        var passes: [[Int]] = [], excess: [Int] = []
        // Each pass's last run of files over one another.
        var runs: [Range<Int>] = []
        for index in order {
            let range = ranges[index]
            var pass = 0
            while pass < passes.count {
                let run = runs[pass]
                if range.lowerBound >= run.upperBound {
                    runs[pass] = range
                    break
                }
                let joined = run.lowerBound..<max(run.upperBound, range.upperBound)
                if (joined.upperBound - 1) / chunkSize - joined.lowerBound / chunkSize < reservation {
                    runs[pass] = joined
                    break
                }
                pass += 1
            }
            if pass == passes.count {
                guard pass < maximumPasses else {
                    excess.append(index)
                    continue
                }
                passes.append([])
                if pass == 0 { passes[0].reserveCapacity(order.count) }
                runs.append(range)
            }
            passes[pass].append(index)
        }
        return (passes, excess)
    }
}
