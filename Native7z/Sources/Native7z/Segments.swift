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

    struct Waiter: ~Copyable {
        let chunk: Int
        let continuation: Continuation<Void, Never>
    }

    struct State: ~Copyable {
        /// Per chunk: its buffer once published (-1 before, -2 after it's given back).
        var buffers: [Int32]
        /// Per chunk: the files that still need it.
        var users: [Int32]
        /// Per substream: the first of its chunks it hasn't given back.
        var nextRelease: [Int32]
        /// The first chunk that failed, and why (every chunk from it in its segment fails).
        var failures: [(range: Range<Int>, error: SevenZipError)] = []
        var waiters = WaiterQueue<Waiter>(capacity: 8)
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
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            if state.users[index] <= 0 {
                state.buffers[index] = -2
                unused = true
            } else {
                state.buffers[index] = buffer
            }
            // Removing none allocates nothing.
            return state.waiters.removeAll { $0.chunk == index }
        }
        if unused { pool.release(buffer, segment: Int(chunkSegments[index])) }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
    }

    /// Chunks `range` won't come: `error` for the writers that need them.
    func fail(_ range: Range<Int>, _ error: SevenZipError) {
        var woken: WaiterQueue<Waiter> = state.withLock { state in
            state.failures.append((range, error))
            return state.waiters.removeAll { range.contains($0.chunk) }
        }
        while let waiter = woken.popFirst() {
            waiter.continuation.resume()
        }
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
        while true {
            let ready: Chunk? = state.withLock { state in Self.ready(&state, index) }
            if let ready { return ready }
            await BytesAsync.wait(in: state) { state, continuation -> Void? in
                if Self.ready(&state, index) != nil { return () }
                state.waiters.append(Waiter(chunk: index, continuation: continuation.take()!))
                return nil
            }
        }
    }

    private static func ready(_ state: inout State, _ index: Int) -> Chunk? {
        for failure in state.failures where failure.range.contains(index) {
            return .failed(failure.error)
        }
        let buffer = state.buffers[index]
        return buffer >= 0 ? .buffer(buffer) : nil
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
    }

    /// Gives back substream `file`'s use of its chunks before `end`, one at a time (each may free a buffer, given back
    /// outside the lock).
    private func release(file: Int, before end: Int) {
        while true {
            let (done, freed, segment): (Bool, Int32, Int32) = state.withLock { state in
                let index = Int(state.nextRelease[file])
                guard index < end else { return (true, -1, 0) }
                state.nextRelease[file] = Int32(index + 1)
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
