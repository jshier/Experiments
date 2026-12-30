internal import Bytes
internal import BytesAsync
internal import Disk

/// Decodes every folder and checks each entry's CRC, writing nothing (`7zz t`): folders in parallel, and a folder of
/// independent runs split as extraction splits it (``ExtractionLayout/independentRuns(_:in:size:minimumSegment:)``),
/// its entries' CRCs combined from the runs' pieces. Each worker has its own coder objects and a 1 MiB buffer.
enum SevenZipVerifier {
    /// A worker's decoders, buffer, and what it found.
    struct Worker {
        let decoder: FolderDecoder
        /// The decoder for a split folder's runs.
        let block: RunDecoder
        let buffer = RawStorage(byteCount: 1 << 20)
        var failures: [SevenZipExtractionFailure] = []
        /// The runs' results, for ``combine(_:items:pieces:pieceCRCs:index:archive:)``.
        var pieces: [(item: Int, piece: Piece)] = []
        /// The runs' CRCs, end to end: each piece's are a range of them (no array a run).
        var pieceCRCs: [UInt32] = []
        /// An item's CRCs, reused across items.
        var crcs: [UInt32] = []
        /// The output of small items that the shares haven't been told of.
        var begun: UInt64 = 0
        /// Whether an item went unchecked (cancelled before or while it was decoded).
        var cancelled = false

        /// Frees the coders' memory (a large item's: it went back with its share of the budget).
        func releaseMemory() {
            decoder.releaseMemory()
            block.releaseMemory()
        }
    }

    /// What one worker decodes at a time: a whole folder, or one of a split folder's independent runs.
    struct Item {
        let folder: Int
        /// The folder's output it decodes, and how: through the folder's coders, or a run's blocks.
        let run: ExtractionLayout.Run
        /// The folder's entries (indices into ``FolderEntries/all``) with bytes in the run: all of a whole folder's.
        let entries: Range<Int>
        /// How a run is decoded.
        let chain: RunChain?
        /// The decoder memory it takes from the budget: 0 for a model small enough to keep.
        let budgeted: Int
        /// The folder's first item (``SevenZipExtractionOptions/beforeVerify`` is called once a folder).
        let isFirst: Bool
        /// For a staged folder: its index in ``Plan/staged``, and the feeds of the ``Stages`` made of them.
        var stage: Int?
        /// For a folder that several tasks may decode: its compressor.
        var lanes: LaneCoder?
    }

    /// A run's result: the CRC of each of its entries' bytes in it, in order, up to the error that stopped it (its
    /// later entries unchecked).
    struct Piece {
        /// Where the CRCs are, in the worker's ``Worker/pieceCRCs`` (in all the workers', once they're done).
        var crcs: Range<Int>
        var error: SevenZipError?
    }

    /// The failures, in archive order.
    ///
    /// - Throws: ``SevenZipError/cancelled`` if a folder went unchecked because the task was cancelled.
    @concurrent
    static func verify(_ archive: ArchiveStorage, options: SevenZipExtractionOptions) async throws(SevenZipError) -> [SevenZipExtractionFailure] {
        let index = FolderEntries(archive)
        let (items, splitFolders, staged) = plan(archive, index: index, options: options)
        let stages = Stages(staged, archive, options: options, into: .memory)
        let shares = items.contains { $0.lanes != nil } ? DecodingShares() : nil
        shares?.add(items.reduce(0) { $0 &+ UInt64($1.run.output.count) })
        // Models too large to keep take their share first (in the workers' arrival order: each item decodes alone, so
        // no order is owed), and are freed after their item. Made only if an item needs it.
        let budget = stages != nil || items.contains { $0.budgeted > 0 } ? AsyncByteBudget(capacity: options.decoderMemory / (stages == nil && shares == nil ? 1 : 2)) : nil
        let beforeVerify = options.beforeVerify
        // Workers by the work: no more than the items, nor one per MiB they decode to (each worker makes its own coders
        // and a 1 MiB buffer). One per 256 KiB halved small archives' wall time for 44–47% more CPU and 3.4x the
        // syscalls: declined (RESULTS.md, 2026-12-12).
        let memory = items.reduce(0) { $0 + $1.budgeted }
        let workers = min(options.decoders(into: .memory, items: items.count, memory: memory), max(1, items.count), 1 + index.bytes >> 20)
        async let firstStage: Void? = stages?.run(archive, options: options, readsWhole: true)
        let results = await forEachClaimed(
            items.count, workers: workers, state: { Worker(decoder: FolderDecoder(archive: archive, readsWhole: true), block: RunDecoder(archive: archive, readsWhole: true)) },
            onCancel: {
                budget?.close()
                stages?.stop()
            }
        ) { position, worker in
            let item = items[position]
            let feed = item.stage.map { stages!.feeds[$0] }
            // Whatever becomes of the item, the runs it reads don't wait for it.
            defer { feed?.finish() }
            // Every item is claimed after cancellation too: each one left is noted unchecked, at once.
            guard !Task.isCancelled else {
                worker.cancelled = true
                return
            }
            if item.isFirst, let beforeVerify { await beforeVerify(item.folder) }
            if item.budgeted > 0, let budget {
                guard await budget.acquire(bytes: item.budgeted) else {
                    // Closed: cancelled.
                    worker.cancelled = true
                    return
                }
            }
            let work = UInt64(item.run.output.count)
            var part: DecodingShares.Part?
            if let shares {
                if work >= DecodingShares.leastByteCount {
                    part = shares.begin(work, on: options.resources, atMost: options.maxDecoders)
                } else {
                    shares.begin(work, batched: &worker.begun)
                }
            }
            if await !verify(item, at: position, feed: feed, budget: budget, index: index, archive: archive, worker: &worker, &part, options) { worker.cancelled = true }
            if item.budgeted > 0, let budget {
                worker.releaseMemory()
                budget.release(item.budgeted)
            }
        } finish: { worker in
            (failures: worker.failures, pieces: worker.pieces, pieceCRCs: worker.pieceCRCs, cancelled: worker.cancelled)
        }
        await firstStage
        options.decoderMemoryHeld?((budget?.largestHeld ?? 0) + (stages?.largestHeld ?? 0))
        guard !results.contains(where: \.cancelled) else { throw .cancelled }
        var failures: [SevenZipExtractionFailure] = []
        for result in results {
            failures += result.failures
        }
        if !splitFolders.isEmpty {
            var pieces = [Piece?](repeating: nil, count: items.count)
            var crcs: [UInt32] = []
            crcs.reserveCapacity(results.reduce(0) { $0 + $1.pieceCRCs.count })
            for result in results {
                for (item, piece) in result.pieces {
                    pieces[item] = Piece(crcs: (piece.crcs.lowerBound + crcs.count)..<(piece.crcs.upperBound + crcs.count), error: piece.error)
                }
                crcs += result.pieceCRCs
            }
            for folderItems in splitFolders {
                failures += combine(items[folderItems.lowerBound].folder, items: items[folderItems], pieces: pieces, pieceCRCs: crcs, index: index, archive: archive)
            }
        }
        // In archive order (each worker's are in its folders' order already).
        if results.count > 1 || !splitFolders.isEmpty { failures.sort { $0.entry.index < $1.entry.index } }
        return failures
    }

    /// The items, in archive order, and the ranges of them that are split folders' runs (one range a folder).
    static func plan(_ archive: ArchiveStorage, index: FolderEntries, options: SevenZipExtractionOptions) -> (
        items: [Item], splitFolders: [Range<Int>], staged: [(index: Int, staged: ExtractionLayout.Staged)]
    ) {
        let database = archive.database
        let keptMemory = options.keptMemory
        var items: [Item] = []
        var splitFolders: [Range<Int>] = []
        var staged: [(index: Int, staged: ExtractionLayout.Staged)] = []
        items.reserveCapacity(index.foldersWithData)
        // A folder no entry reads (a hostile header's) isn't decoded.
        for folderIndex in database.folders.indices where index.count(folderIndex) > 0 {
            let folder = database.folders[folderIndex]
            let entries = index.starts[folderIndex]..<index.starts[folderIndex + 1]
            let size = folder.unpackSize(in: database)
            // A folder its decoder refuses fails whole, when it's started.
            let decodable: Bool
            do throws(SevenZipError) {
                try FolderDecoder.check(folder, in: database, hasPassword: archive.password != nil)
                decodable = true
            } catch {
                decodable = false
            }
            guard decodable, let split = ExtractionLayout.independentRuns(folder, in: archive, size: size, minimumSegment: options.leastRun(of: size, into: .memory)) else {
                // Staged, unless its other coders take a share of the budget: one waiting for it could keep the runs of another from being read.
                let found = decodable ? ExtractionLayout.stagedRuns(folder, in: archive, end: size, minimumSegment: options.leastRun(of: size, into: .memory)) : nil
                let rest = found.map { FolderDecoder.memory(of: folder, in: archive, except: $0.coder) }
                let isStaged = rest.map { $0.model <= keptMemory } ?? false
                let memory = isStaged ? rest! : FolderDecoder.memory(of: folder, in: archive)
                let stage = isStaged ? staged.count : nil
                if isStaged { staged.append((folderIndex, found!)) }
                items.append(Item(
                    folder: folderIndex, run: ExtractionLayout.Run(output: 0..<size, packed: nil), entries: entries, chain: nil,
                    budgeted: memory.model > keptMemory ? memory.total : 0, isFirst: true, stage: stage,
                    lanes: isStaged || !decodable ? nil : LaneCoder(folder, in: database)
                ))
                continue
            }
            // Each run's entries: from the first ending after its start to the last starting before its end (the
            // last run takes every entry left, so an empty one at the folder's end is checked). Entries are back to
            // back in folder order. An empty entry on a boundary between runs is in neither: its CRC is that of no
            // bytes.
            let firstItem = items.count
            var first = entries.lowerBound
            for (number, run) in split.runs.enumerated() {
                while first < entries.upperBound, end(of: index.all[first], in: archive) <= run.output.lowerBound {
                    first += 1
                }
                var last = first
                if number == split.runs.count - 1 {
                    last = entries.upperBound
                } else {
                    while last < entries.upperBound, archive.entries[index.all[last]].folderOffset < run.output.upperBound {
                        last += 1
                    }
                }
                let memory = FolderDecoder.memory(of: folder, in: archive, output: run.output.count)
                items.append(Item(
                    folder: folderIndex, run: run, entries: first..<max(first, last), chain: split.chain,
                    budgeted: memory.model > keptMemory ? memory.total : 0, isFirst: number == 0
                ))
            }
            splitFolders.append(firstItem..<items.count)
        }
        return (items, splitFolders, staged)
    }

    /// Where an entry's bytes end in its folder's output.
    private static func end(of entry: Int, in archive: ArchiveStorage) -> Int {
        archive.entries[entry].folderOffset &+ Int(clamping: archive.entries[entry].size)
    }

    /// One item: a whole folder's entries checked (their failures appended to the worker's), or a run's piece kept for
    /// ``combine(_:items:pieces:pieceCRCs:index:archive:)``.
    ///
    /// - Returns: `false` if the task was cancelled before the item was checked (its results so far are dropped).
    private nonisolated(nonsending) static func verify(
        _ item: Item, at position: Int, feed: StageFeed?, budget: AsyncByteBudget?, index: FolderEntries, archive: ArchiveStorage, worker: inout Worker,
        _ part: inout DecodingShares.Part?, _ options: SevenZipExtractionOptions
    ) async -> Bool {
        // Taken from the worker, so the array has one reference and keeps its capacity.
        var crcs: [UInt32] = []
        swap(&crcs, &worker.crcs)
        defer { swap(&crcs, &worker.crcs) }
        crcs.removeAll(keepingCapacity: true)
        var error: SevenZipError?
        var isChecked = false
        if let coder = item.lanes, let count = part?.lanes, count > 1, let source = coder.source(archive, lanes: count, options: options, into: .memory, readsWhole: true) {
            options.onLanes?(.split)
            let decoder = worker.decoder, buffer = worker.buffer
            isChecked = await source.withDecoding { _ in
                let feed = LaneFeed(source, size: coder.size)
                do throws(SevenZipError) {
                    let stream = try decoder.start(item.folder, feed: (coder.coder, feed))
                    try await checksum(item, stream: stream, runs: feed, index: index, archive: archive, buffer: buffer, into: &crcs, &part)
                    return true
                } catch {
                    return false
                }
            }
            if !isChecked {
                options.onLanes?(.gaveUp)
                crcs.removeAll(keepingCapacity: true)
            }
        }
        if !isChecked {
            do throws(SevenZipError) {
                let runs = feed.map { RunFeed($0) }
                let stream: FolderStream = if let chain = item.chain {
                    try worker.block.start(chain, item.run)
                } else {
                    try worker.decoder.start(item.folder, feed: runs.map { (feed!.coder, $0) })
                }
                try await checksum(item, stream: stream, runs: runs, index: index, archive: archive, buffer: worker.buffer, into: &crcs, &part)
            } catch let stopped {
                if stopped == .cancelled { return false }
                error = stopped
                if let feed, let budget {
                    // What a run decoded before what stopped it went with its chunk, up to 2 MiB of files that are intact: decoded again in one piece, to say which
                    // aren't. (Waiting for the budget here is safe: whoever has some waits for nothing.)
                    feed.finish()
                    let memory = FolderDecoder.memory(of: archive.database.folders[item.folder], in: archive).total
                    guard await budget.acquire(bytes: memory) else { return false }
                    defer {
                        worker.releaseMemory()
                        budget.release(memory)
                    }
                    crcs.removeAll(keepingCapacity: true)
                    error = nil
                    do throws(SevenZipError) {
                        try await checksum(item, stream: worker.decoder.start(item.folder), runs: nil, index: index, archive: archive, buffer: worker.buffer, into: &crcs, &part)
                    } catch let stopped {
                        if stopped == .cancelled { return false }
                        error = stopped
                    }
                }
            }
        }
        if item.run.packed != nil {
            let start = worker.pieceCRCs.count
            worker.pieceCRCs += crcs
            worker.pieces.append((position, Piece(crcs: start..<worker.pieceCRCs.count, error: error)))
            return true
        }
        let encrypted = archive.blamesPassword(archive.database.folders[item.folder].isEncrypted)
        for (offset, crc) in crcs.enumerated() {
            let entry = archive.entries[index.all[item.entries.lowerBound + offset]]
            if let expected = entry.crc, expected != crc {
                worker.failures.append(failure(entry, .crcMismatch("", expected: expected, actual: crc), encrypted: encrypted))
            }
        }
        // The rest of the folder can't be read past a decoding failure.
        if let error {
            for later in (item.entries.lowerBound + crcs.count)..<item.entries.upperBound {
                worker.failures.append(failure(archive.entries[index.all[later]], error, encrypted: encrypted))
            }
        }
        return true
    }

    /// Decodes the item's output from `stream`, appending to `crcs` the CRC of each of its entries' bytes in it, in
    /// order.
    ///
    /// - Throws: What stopped it (``SevenZipError/cancelled`` included): the entries from `crcs.count` on are unchecked.
    private nonisolated(nonsending) static func checksum(
        _ item: Item, stream: FolderStream, runs: any CoderFeed?, index: FolderEntries, archive: ArchiveStorage, buffer: RawStorage, into crcs: inout [UInt32],
        _ part: inout DecodingShares.Part?
    ) async throws(SevenZipError) {
        var position = item.run.output.lowerBound
        for slot in item.entries {
            let entry = archive.entries[index.all[slot]]
            let start = max(entry.folderOffset, item.run.output.lowerBound)
            let end = min(end(of: index.all[slot], in: archive), item.run.output.upperBound)
            // Bytes before the entry (no other entry's: the folder's substreams are back to back).
            try skip(start - position, stream: stream, buffer: buffer)
            position = start
            var crc: UInt32 = 0
            var remaining = end - start
            while remaining > 0 {
                // A buffer at a time: a large folder stops soon after its task is cancelled.
                if Task.isCancelled { throw .cancelled }
                let count = min(remaining, buffer.byteCount)
                await runs?.prepare(count)
                // Unsafe: the buffer's bytes, to decode into. Safe: `count` is within it, and the worker owns it.
                let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
                    try stream.fill(&output)
                    return output.byteCount
                }
                guard read == count else { throw .decoding(.insufficientData, "") }
                crc = CRC32.checksum(buffer.bytes(0..<count), continuing: crc)
                remaining -= count
                position += count
                part?.add(count)
            }
            crcs.append(crc)
        }
    }

    /// A split folder's entries checked from its runs' pieces, in order: each entry's CRC is its pieces' combined; an
    /// entry a run couldn't check fails with that run's error (the runs after it are checked on their own). Every entry
    /// of the folder is checked: an empty one in no run (at the start, or on a boundary) against the CRC of no bytes.
    private static func combine(
        _ folderIndex: Int, items: ArraySlice<Item>, pieces: [Piece?], pieceCRCs: [UInt32], index: FolderEntries, archive: ArchiveStorage
    ) -> [SevenZipExtractionFailure] {
        let folder = archive.database.folders[folderIndex]
        let entries = index.starts[folderIndex]..<index.starts[folderIndex + 1]
        var crcs = [UInt32](repeating: 0, count: entries.count)
        var errors = [SevenZipError?](repeating: nil, count: entries.count)
        for position in items.indices {
            let item = items[position]
            // Every piece is there: a run left unchecked cancels the verification.
            guard let piece = pieces[position] else { continue }
            for (offset, crc) in pieceCRCs[piece.crcs].enumerated() {
                let slot = item.entries.lowerBound + offset
                let entry = archive.entries[index.all[slot]]
                let start = max(entry.folderOffset, item.run.output.lowerBound)
                let end = min(end(of: index.all[slot], in: archive), item.run.output.upperBound)
                crcs[slot - entries.lowerBound] = CRC32.combine(crcs[slot - entries.lowerBound], crc, secondLength: max(0, end - start))
            }
            if let error = piece.error {
                for slot in (item.entries.lowerBound + piece.crcs.count)..<item.entries.upperBound where errors[slot - entries.lowerBound] == nil {
                    errors[slot - entries.lowerBound] = error
                }
            }
        }
        let encrypted = archive.blamesPassword(folder.isEncrypted)
        var failures: [SevenZipExtractionFailure] = []
        for slot in entries {
            let entry = archive.entries[index.all[slot]]
            if let error = errors[slot - entries.lowerBound] {
                failures.append(failure(entry, error, encrypted: encrypted))
            } else if let expected = entry.crc, expected != crcs[slot - entries.lowerBound] {
                failures.append(failure(entry, .crcMismatch("", expected: expected, actual: crcs[slot - entries.lowerBound]), encrypted: encrypted))
            }
        }
        return failures
    }

    private static func failure(_ entry: SevenZipEntry, _ error: SevenZipError, encrypted: Bool) -> SevenZipExtractionFailure {
        SevenZipExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path, encrypted: encrypted))
    }

    /// Each folder's entries with data, in archive order, in one flat array: folder `f`'s are
    /// `entries[starts[f]..<starts[f + 1]]`.
    struct FolderEntries: Sendable {
        let starts: [Int]
        let all: [Int]
        /// The folders with an entry with data.
        let foldersWithData: Int
        /// What those entries hold.
        let bytes: Int

        init(_ archive: ArchiveStorage) {
            let folderCount = archive.database.folders.count
            var starts = [Int](repeating: 0, count: folderCount + 1)
            var bytes = 0
            for entry in archive.entries where entry.hasData {
                starts[entry.folder + 1] += 1
                bytes &+= Int(clamping: entry.size)
            }
            var foldersWithData = 0
            for folder in 0..<folderCount {
                if starts[folder + 1] > 0 { foldersWithData += 1 }
                starts[folder + 1] += starts[folder]
            }
            // Placed by a cursor per folder: the starts, moved along (and moved back after).
            var all = [Int](repeating: 0, count: starts[folderCount])
            for entry in archive.entries where entry.hasData {
                all[starts[entry.folder]] = entry.index
                starts[entry.folder] += 1
            }
            for folder in stride(from: folderCount, to: 0, by: -1) {
                starts[folder] = starts[folder - 1]
            }
            starts[0] = 0
            self.starts = starts
            self.all = all
            self.foldersWithData = foldersWithData
            self.bytes = bytes
        }

        func count(_ folder: Int) -> Int {
            starts[folder + 1] - starts[folder]
        }
    }

    /// Decodes `count` bytes of `stream` into `buffer` and drops them (also the contents reads' way past unselected
    /// entries).
    static func skip(_ count: Int, stream: FolderStream, buffer: RawStorage) throws(SevenZipError) {
        var remaining = count
        while remaining > 0 {
            if Task.isCancelled { throw .cancelled }
            let chunk = min(remaining, buffer.byteCount)
            // Unsafe: the buffer's bytes, to decode into. Safe: `chunk` is within it, and the worker owns it.
            let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<chunk) { output throws(SevenZipError) -> Int in
                try stream.fill(&output)
                return output.byteCount
            }
            guard read == chunk else { throw .decoding(.insufficientData, "") }
            remaining -= chunk
        }
    }
}
