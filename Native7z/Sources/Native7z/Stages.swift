internal import Bytes
internal import BytesAsync
internal import Disk

// Folders in two stages (``ExtractionLayout/Staged``): the compressor's runs decoded side by side into chunks, as a split folder's segments are, and the rest
// of the folder's coders (Delta, or BCJ2 with its small streams) in order over them, by the worker that has the folder.
//
// The runs have workers, a pool, and a budget of their own, so a folder's worker may wait for them whatever the other workers wait for:
// - It takes the chunks in order, and the pool and the budget are granted in that order: the run it waits for always has its share.
// - It holds four chunks at most: ``RunFeed/slice`` and what the coders read ahead are less than a chunk, and only a run's last chunk is shorter, in a run of
//   ``Stages/leastRun`` (the end of one chunk, a run's short last one, a run of one chunk, and the start of the next). The pool has room for three beside the
//   most a segment reserves (half of it, of ``leastCapacity`` at least), so the segment it waits for always gets its turn.
// - Folders are taken in order, by the workers as by the runs.

/// A staged folder's runs, for the worker that decodes the rest of it.
struct StageFeed: Sendable {
    /// The compressor's output, as a folder of one file.
    let table: FolderTable
    /// The coder they stand for, by its place in the folder.
    let coder: Int

    /// No more of it is wanted: what's still to come goes back as it's decoded. After it's all been read, too.
    func finish() {
        table.releaseAll(file: 0)
    }
}

/// The first stage of an archive's staged folders.
struct Stages: Sendable {
    private let segments: [Segment]
    private let pool: AsyncSegmentBufferPool
    private let budget: AsyncOrderedByteBudget
    private let decoders: Int
    /// The folders', in their order.
    let feeds: [StageFeed]

    /// The size of a chunk: more than ``RunFeed/slice`` and what the coders read ahead of it.
    static let chunkSize = 2 << 20

    /// The least output of a run (a folder's last may be shorter): the chunks a folder's worker holds at once would be any number with less.
    static let leastRun = 1 << 20
    /// The least the pool holds: a folder's worker may hold three chunks and wait for a segment that reserves half of it.
    static let leastCapacity = 6

    /// `folders`, by their index in the archive; `nil` for none.
    init?(_ folders: [(index: Int, staged: ExtractionLayout.Staged)], _ archive: ArchiveStorage, options: SevenZipExtractionOptions, into output: DecodedOutput) {
        guard !folders.isEmpty else { return nil }
        let count = folders.reduce(0) { $0 + $1.staged.runs.count }
        var memories: [FolderDecoder.Memory] = []
        memories.reserveCapacity(count)
        var bytes = 0, longest = 0
        for (index, staged) in folders {
            for run in staged.runs {
                memories.append(FolderDecoder.memory(of: archive.database.folders[index], in: archive, output: run.decodedCount, only: staged.coder))
                bytes += run.output.count
                longest = max(longest, run.output.count)
            }
        }
        decoders = options.decoders(into: output, items: count, memory: memories.reduce(0) { $0 + $1.total })
        // Whole runs, though fewer are decoded at a time then: they're read in order, so one that doesn't fit in its share waits for all before it to be read, and the rest
        // of it decodes alone. (Half of what there is at most: ``leastCapacity``.)
        let wanted = min(bytes, longest * (decoders + 1))
        let resources = options.resources, given = max(options.decodingMemory, options.decoderMemory)
        // (As much as the machine has for whole units, unless less than its own choice was asked for.)
        let memory = given >= max(resources.decodedChunkMemory, resources.dictionaryMemory) ? max(given, resources.wholeUnitMemory) : given
        let capacity = max(Self.leastCapacity, min(wanted, memory / 2) / Self.chunkSize + decoders)
        pool = AsyncSegmentBufferPool(
            segments: count, bufferSize: Self.chunkSize, capacity: capacity,
            maximumReservation: max(2, capacity / max(2, decoders), min((longest + Self.chunkSize - 1) / Self.chunkSize, capacity / 2))
        )
        budget = AsyncOrderedByteBudget(capacity: options.decoderMemory / 2)
        var segments: [Segment] = [], feeds: [StageFeed] = []
        segments.reserveCapacity(count)
        for (index, staged) in folders {
            var starts: [Int] = [], numbers: [Int32] = [], ranges: [Range<Int>] = []
            for (number, run) in staged.runs.enumerated() {
                let first = starts.count
                for start in stride(from: run.output.lowerBound, to: run.output.upperBound, by: Self.chunkSize) {
                    starts.append(start)
                    numbers.append(Int32(segments.count + number))
                }
                ranges.append(first..<starts.count)
            }
            let end = staged.runs.last!.output.upperBound
            starts.append(end)
            let table = FolderTable(
                folder: index, isEncrypted: staged.chain.cipher != nil, chunkStarts: starts, chunkSegments: numbers, fileStarts: [0, end], linkSubstreams: [],
                pool: pool
            )
            for (run, chunks) in zip(staged.runs, ranges) {
                segments.append(Segment(table: table, index: segments.count, chunks: chunks, run: run, chain: staged.chain, memory: memories[segments.count], feed: nil))
            }
            feeds.append(StageFeed(table: table, coder: staged.coder))
        }
        self.segments = segments
        self.feeds = feeds
    }

    /// Decodes every run, as the folders' workers read them.
    @concurrent
    func run(_ archive: ArchiveStorage, options: SevenZipExtractionOptions, readsWhole: Bool) async {
        await FolderWorkers.run(
            archive, segments: segments, pool: pool, budget: budget, count: min(decoders, segments.count), keptMemory: options.keptMemory, readsWhole: readsWhole
        )
    }

    /// The most of the budget held at once.
    var largestHeld: Int { budget.largestHeld }

    /// Ends every wait: no more will be read.
    func stop() {
        pool.close()
        budget.close()
    }
}

/// A staged folder's runs as the coder after them reads them, in order: only what ``prepare(_:)`` waited for.
final class RunFeed: CoderFeed {
    /// The most a folder's worker decodes between two ``prepare(_:)``s.
    static let slice = 1 << 20
    /// More than the coders take beyond what they put out: two buffers (``StreamInput``'s, ``FilterStream``'s).
    static let readAhead = 768 << 10

    private let source: StageFeed
    /// The chunks waited for and not given back, from the one being read.
    private var held: [Int32] = []
    private var first = 0
    /// The next byte, in the compressor's output.
    private var position = 0
    private var failure: SevenZipError?

    init(_ source: StageFeed) {
        self.source = source
    }

    /// Waits for what the coders read to put out `count` more bytes, at most ``slice``.
    nonisolated(nonsending) func prepare(_ count: Int) async {
        let table = source.table
        while failure == nil, first + held.count < table.chunkCount, table.chunkStarts[first + held.count] < position + count + Self.readAhead {
            switch await table.wait(for: first + held.count) {
            case let .buffer(buffer): held.append(buffer)
            case let .failed(error): failure = error
            }
        }
    }

    func read(into output: inout OutputRawSpan) throws(SevenZipError) -> Bool {
        guard output.freeCapacity > 0 else { return true }
        let table = source.table
        guard let buffer = held.first else {
            if let failure { throw failure }
            assert(first == table.chunkCount, "read past what was waited for")
            return false
        }
        let start = table.chunkStarts[first], end = table.chunkStarts[first + 1]
        let count = min(end - position, output.freeCapacity)
        output.append(copying: table.pool.storage(buffer).bytes((position - start)..<(position - start + count)))
        position += count
        if position == end {
            table.release(file: 0, through: first)
            held.removeFirst()
            first += 1
        }
        return true
    }
}
