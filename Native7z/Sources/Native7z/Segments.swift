internal import Bytes
internal import BytesAsync
internal import Disk
internal import Synchronization

// Decoding folders apart from the writers: a solid folder's files, a large file's folder, and each LZMA2 block of
// either, decoded by a pool of workers into chunk buffers that the writers of the folder's files read as they arrive.
//
// - A *segment* is what one worker decodes from start to end: a whole folder (its coder graph), or one of its LZMA2
//   blocks (a run of chunks that starts with a dictionary reset: 7-Zip's multithreaded encoder writes one every few
//   dictionaries' worth), each decoded on its own.
// - A segment's output is cut into *chunks* of the pool's `bufferSize` (its last shorter), each in a buffer of
//   BytesAsync's `AsyncSegmentBufferPool`, published in its folder's ``FolderTable`` for the files that overlap it, and
//   given back when the last of them has written its part.
//
// Memory is bounded twice, both in segment order:
// - The chunks, by the pool: a segment reserves its buffers before it decodes (up to `maximumReservation` chunks, its
//   whole output when that's smaller), and cycles them (a chunk's buffer freed once written makes room for its next).
//   Reserving in order means the earliest segment that isn't written always has its buffers, and its files come first
//   in the writers' queue: there's always progress (ExtractionTests' `segmentsReserveInOrder` covers small pools).
// - The decoders' windows and models, by an `AsyncOrderedByteBudget` (`SevenZipExtractionOptions.decoderMemory`): a
//   segment takes its estimate (`FolderDecoder.memory`) once it has its buffers, with the segment's number as its
//   ticket, so the earliest segment is never starved by later ones; one that won't decode passes its ticket.

/// One segmented folder's chunks: which are decoded, which buffer holds each, and how many of the folder's files still
/// need each one.
final class FolderTable: Sendable {
    let folder: Int
    let isEncrypted: Bool
    /// Where each chunk starts in the folder's data, and the end: chunk `k` is `chunkStarts[k]..<chunkStarts[k + 1]`.
    let chunkStarts: [Int]
    /// The segment each chunk belongs to (the pool's numbering).
    let chunkSegments: [Int32]
    /// Where each of the folder's substreams starts in its data, and the end.
    let fileStarts: [Int]
    /// The substreams that are symbolic links: their targets are copied out as their chunks are decoded.
    let linkSubstreams: [Int]
    let pool: AsyncSegmentBufferPool
    /// The links' targets, back to back in `linkSubstreams`' order (link `k`'s start is `fileStarts[linkSubstreams[k]]
    /// - captureBase[k]`), or `nil` without links. Written outside the lock by the worker publishing each chunk, each
    /// byte by the one chunk holding it (chunks are published once, and the bytes are copied before the chunk is
    /// published, while its worker still owns its buffer); read only once every worker has finished (`withCapture`).
    private let captures: RawStorage?
    /// Per link: what to subtract from a folder offset in its target to get its offset in `captures`.
    private let captureBase: [Int]
    private let state: Mutex<State>

    struct State: ~Copyable {
        /// Per chunk: its buffer once published (-1 before, -2 after it's given back).
        var buffers: [Int32]
        /// Per chunk: the files that still need it.
        var users: [Int32]
        /// Per substream: the first of its chunks it hasn't given back.
        var nextRelease: [Int32]
        /// The first chunk that failed, and why (every chunk from it in its segment fails).
        var failures: [(range: Range<Int>, error: SevenZipError)] = []
        var waiters = WaiterQueue<KeyedWaiter<Void>>(capacity: 8)
        /// The files whose chunks are taken in any order: few, since only large ones are.
        var unordered: [Unordered] = []
    }

    /// A file's chunks, which its writer takes as they're decoded (``takeAny(file:)``).
    struct Unordered {
        let file: Int
        let chunks: Range<Int>
        /// Those published and not taken yet.
        var ready: [Int32]
        /// Those the file has given back. (The first and the last may be other files' too.)
        var given: [Bool]
    }

    /// A chunk as a writer gets it.
    enum Chunk {
        case buffer(Int32)
        case failed(SevenZipError)
    }

    init(folder: Int, isEncrypted: Bool, chunkStarts: [Int], chunkSegments: [Int32], fileStarts: [Int], linkSubstreams: [Int], pool: AsyncSegmentBufferPool) {
        self.folder = folder
        self.isEncrypted = isEncrypted
        self.chunkStarts = chunkStarts
        self.chunkSegments = chunkSegments
        self.fileStarts = fileStarts
        self.linkSubstreams = linkSubstreams
        self.pool = pool
        let chunkCount = chunkStarts.count - 1
        // Each chunk's users: the files (not links, not empty ones) overlapping it.
        var users = [Int32](repeating: 0, count: chunkCount)
        var nextRelease = [Int32](repeating: 0, count: max(fileStarts.count - 1, 0))
        var chunk = 0
        var link = 0
        for file in 0..<(fileStarts.count - 1) {
            let start = fileStarts[file], end = fileStarts[file + 1]
            while chunk < chunkCount, chunkStarts[chunk + 1] <= start {
                chunk += 1
            }
            nextRelease[file] = Int32(chunk)
            // Links and empty files use no chunk: nothing to give back.
            if link < linkSubstreams.count, linkSubstreams[link] == file {
                link += 1
                nextRelease[file] = .max
                continue
            }
            guard end > start else {
                nextRelease[file] = .max
                continue
            }
            var k = chunk
            while k < chunkCount, chunkStarts[k] < end {
                users[k] += 1
                k += 1
            }
        }
        var captureBase = [Int]()
        captureBase.reserveCapacity(linkSubstreams.count)
        var captureBytes = 0
        for substream in linkSubstreams {
            captureBase.append(fileStarts[substream] - captureBytes)
            captureBytes += fileStarts[substream + 1] - fileStarts[substream]
        }
        self.captureBase = captureBase
        if linkSubstreams.isEmpty {
            captures = nil
        } else {
            let storage = RawStorage(byteCount: captureBytes, alignment: RawStorage.small)
            // Unsafe: the storage's bytes, initialized. Safe: `captureBytes` is within it (its size), and no one else
            // has it yet. Zeros: a chunk that never comes (stopped) leaves no uninitialized bytes to read.
            unsafe storage.base.initializeMemory(as: UInt8.self, repeating: 0, count: captureBytes)
            captures = storage
        }
        state = Mutex(State(buffers: [Int32](repeating: -1, count: chunkCount), users: users, nextRelease: nextRelease))
    }

    var chunkCount: Int { chunkStarts.count - 1 }

    /// The chunk holding folder offset `offset` (the first, for an empty range at a chunk's start).
    func chunk(containing offset: Int) -> Int {
        var low = 0, high = chunkCount - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if chunkStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low
    }

    // MARK: The workers' side

    /// Chunk `index` is decoded into buffer `buffer`: wakes the writers waiting for it, and copies out the link
    /// targets it holds.
    func publish(_ index: Int, buffer: Int32) {
        let chunkStart = chunkStarts[index], chunkEnd = chunkStarts[index + 1]
        // The links overlapping the chunk, copied before it's published (the worker still owns the buffer, and each
        // byte is this chunk's alone): no lock.
        if let captures {
            let storage = pool.storage(buffer)
            var link = firstLink(endingAfter: chunkStart)
            while link < linkSubstreams.count {
                let substream = linkSubstreams[link]
                let start = max(fileStarts[substream], chunkStart), end = min(fileStarts[substream + 1], chunkEnd)
                guard start < end else {
                    if fileStarts[substream] >= chunkEnd { break }
                    link += 1
                    continue
                }
                // Unsafe: copies the chunk's bytes into the link's place in `captures`. Safe: `start..<end` is within
                // the chunk (its buffer holds `chunkStart..<chunkEnd`) and within the link's target (its place, from
                // `captureBase`, within `captures`); no other chunk holds these bytes, and they're read only after
                // every worker has finished.
                unsafe captures.pointer(start - captureBase[link])
                    .copyMemory(from: storage.pointer(start - chunkStart), byteCount: end - start)
                link += 1
            }
        }
        // Whether no file needs the chunk (every one of them was given back already): its buffer goes back at once.
        var unused = false
        let woken: WaiterQueue<KeyedWaiter<Void>> = state.withLock { state in
            if state.users[index] <= 0 {
                state.buffers[index] = -2
                unused = true
            } else {
                state.buffers[index] = buffer
            }
            guard !unused else { return state.waiters.removeAll { $0.key == index } }
            for place in state.unordered.indices where state.unordered[place].chunks.contains(index) {
                state.unordered[place].ready.append(Int32(index))
            }
            let unordered = state.unordered
            // Removing none allocates nothing.
            return state.waiters.removeAll { waiter in
                waiter.key == index || waiter.key < 0 && unordered.contains { Self.anyKey($0.file) == waiter.key && $0.chunks.contains(index) }
            }
        }
        if unused { pool.release(buffer, segment: Int(chunkSegments[index])) }
        woken.resumeAll()
    }

    /// Chunks `range` won't come: `error` for the writers that need them.
    func fail(_ range: Range<Int>, _ error: SevenZipError) {
        let woken: WaiterQueue<KeyedWaiter<Void>> = state.withLock { state in
            state.failures.append((range, error))
            let files = state.unordered.filter { $0.chunks.overlaps(range) }.map { Self.anyKey($0.file) }
            return state.waiters.removeAll { range.contains($0.key) || files.contains($0.key) }
        }
        woken.resumeAll()
    }

    /// The first link whose target ends after folder offset `offset` (`linkSubstreams.count` if none).
    private func firstLink(endingAfter offset: Int) -> Int {
        var low = 0, high = linkSubstreams.count
        while low < high {
            let middle = (low + high) / 2
            if fileStarts[linkSubstreams[middle] + 1] <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The index in `linkSubstreams` of `substream` (sorted: a binary search), or `nil` if it isn't a captured link.
    func link(ofSubstream substream: Int) -> Int? {
        var low = 0, high = linkSubstreams.count
        while low < high {
            let middle = (low + high) / 2
            if linkSubstreams[middle] < substream { low = middle + 1 } else { high = middle }
        }
        return low < linkSubstreams.count && linkSubstreams[low] == substream ? low : nil
    }

    /// Whether link `link`'s target came, once every chunk is decoded: its chunks' failure if they failed.
    func capture(_ link: Int) -> Result<Void, SevenZipError> {
        state.withLock { state in
            let substream = linkSubstreams[link]
            let start = fileStarts[substream], end = fileStarts[substream + 1]
            for failure in state.failures {
                let first = chunk(containing: start), last = chunk(containing: max(start, end - 1))
                if failure.range.overlaps(first..<(last + 1)) { return .failure(failure.error) }
            }
            return .success(())
        }
    }

    /// Link `link`'s target, once every folder worker has finished (a captured one: ``capture(_:)`` succeeded).
    func withCapture<R, E: Error>(_ link: Int, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        let substream = linkSubstreams[link]
        let start = fileStarts[substream], end = fileStarts[substream + 1]
        guard let captures else { return try body(RawSpan()) }
        return try body(captures.bytes((start - captureBase[link])..<(end - captureBase[link])))
    }

    // MARK: The writers' side

    /// Waits for chunk `index`.
    func wait(for index: Int) async -> Chunk {
        await BytesAsync.wait(in: state) { state, _ in
            Self.ready(&state, index)
        } park: { state, continuation in
            state.waiters.append(KeyedWaiter(key: index, continuation: continuation))
        }
    }

    private static func ready(_ state: inout State, _ index: Int) -> Chunk? {
        for failure in state.failures where failure.range.contains(index) {
            return .failed(failure.error)
        }
        let buffer = state.buffers[index]
        return buffer >= 0 ? .buffer(buffer) : nil
    }

    // A large file's writer can take its chunks in any order. Then no decoder waits for those before its own to be written, and few
    // buffers do for each: in order, a run that doesn't fit in what its decoder may hold stands still until the writer comes to it, and the runs decode one after
    // another (4 GB in 128 MiB blocks: 13 s, not 1).

    /// Whether `file` has part of a run that doesn't fit in the buffers its decoder may hold: only then does writing in order hold up decoders. Where every run
    /// fits, chunks out of order only cost the disk (4.8 GB in runs of 16 MiB: a median of 1.14 s, and up to 5 s, where in order takes 0.92).
    ///
    /// - Precondition: The file isn't empty.
    func hasLongRun(file: Int) -> Bool {
        var segment: Int32 = -1, count = 0
        for index in chunk(containing: fileStarts[file])...chunk(containing: fileStarts[file + 1] - 1) {
            count = chunkSegments[index] == segment ? count + 1 : 1
            segment = chunkSegments[index]
            if count > pool.maximumReservation { return true }
        }
        return false
    }

    /// What a writer waiting for any chunk of `file` waits for, among the chunks' numbers.
    private static func anyKey(_ file: Int) -> Int { -1 - file }

    /// Lets `file`'s writer take its chunks as they come (``takeAny(file:)``), each given back once written (``giveBack(_:file:)``). None may be kept for later, its first or
    /// its last neither: the pool may have no more than what the next run waits for.
    ///
    /// - Returns: Its chunks.
    /// - Precondition: The file isn't empty.
    func beginAnyOrder(file: Int) -> Range<Int> {
        let chunks = chunk(containing: fileStarts[file])..<(chunk(containing: fileStarts[file + 1] - 1) + 1)
        state.withLock { state in
            let ready = chunks.filter { state.buffers[$0] >= 0 }.map { Int32($0) }
            state.unordered.append(Unordered(file: file, chunks: chunks, ready: ready, given: [Bool](repeating: false, count: chunks.count)))
        }
        return chunks
    }

    /// Waits for any of the chunks ``beginAnyOrder(file:)`` gave that hasn't been taken: the first of those that are there.
    ///
    /// - Returns: Its number, and its buffer; or why one of them won't come (of those known, the first in the file).
    func takeAny(file: Int) async -> (index: Int, chunk: Chunk) {
        await BytesAsync.wait(in: state) { state, isRecheck in
            guard let place = state.unordered.firstIndex(where: { $0.file == file }) else { return (0, .failed(.cancelled)) }
            let chunks = state.unordered[place].chunks
            if let failure = state.failures.filter({ $0.range.overlaps(chunks) }).min(by: { $0.range.lowerBound < $1.range.lowerBound }) {
                return (failure.range.lowerBound, .failed(failure.error))
            }
            guard let next = state.unordered[place].ready.indices.min(by: { state.unordered[place].ready[$0] < state.unordered[place].ready[$1] }) else { return nil }
            let index = Int(state.unordered[place].ready[next])
            // (What the recheck gives is asked for again: a chunk taken then would be lost.)
            if !isRecheck { state.unordered[place].ready.remove(at: next) }
            return (index, .buffer(state.buffers[index]))
        } park: { state, continuation in
            state.waiters.append(KeyedWaiter(key: Self.anyKey(file), continuation: continuation))
        }
    }

    /// `file` has written its part of chunk `index`, which ``takeAny(file:)`` gave.
    func giveBack(_ index: Int, file: Int) {
        let buffer: Int32 = state.withLock { state in
            guard let place = state.unordered.firstIndex(where: { $0.file == file }) else { return -1 }
            state.unordered[place].given[index - state.unordered[place].chunks.lowerBound] = true
            state.users[index] -= 1
            guard state.users[index] == 0 else { return -1 }
            let buffer = state.buffers[index]
            state.buffers[index] = -2
            return buffer
        }
        if buffer >= 0 { pool.release(buffer, segment: Int(chunkSegments[index])) }
    }

    /// Substream `file` has written its part of chunk `index` (and of every chunk before it).
    func release(file: Int, through index: Int) {
        release(file: file, before: index + 1)
    }

    /// Substream `file` is done (written, skipped, or failed): its chunks not given back yet go back.
    func releaseAll(file: Int) {
        let end = fileStarts[file + 1]
        let last = fileStarts[file] < end ? chunk(containing: end - 1) + 1 : 0
        release(file: file, before: last)
        state.withLock { state in
            if let place = state.unordered.firstIndex(where: { $0.file == file }) { state.unordered.remove(at: place) }
        }
    }

    /// Gives back substream `file`'s use of its chunks before `end`, one at a time (each may free a buffer, given back
    /// outside the lock).
    private func release(file: Int, before end: Int) {
        while true {
            let (done, freed, segment): (Bool, Int32, Int32) = state.withLock { state in
                let index = Int(state.nextRelease[file])
                guard index < end else { return (true, -1, 0) }
                state.nextRelease[file] = Int32(index + 1)
                // (Given back already, in whatever order.)
                if let taken = state.unordered.first(where: { $0.file == file }), taken.given[index - taken.chunks.lowerBound] { return (false, -1, 0) }
                state.users[index] -= 1
                guard state.users[index] == 0, state.buffers[index] >= 0 else { return (false, -1, 0) }
                let buffer = state.buffers[index]
                state.buffers[index] = -2
                return (false, buffer, chunkSegments[index])
            }
            if freed >= 0 { pool.release(freed, segment: Int(segment)) }
            if done { return }
        }
    }
}
