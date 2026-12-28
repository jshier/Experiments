public import Bytes
import BytesAsync
public import Disk

public extension CabinetArchive {
    /// Decodes every folder and checks its data blocks, writing nothing (`cabextract -t`): the failures, in the archive's
    /// order, then the set's own problems (empty if the cabinets are intact and all there).
    ///
    /// Cabinets have no checksums of files, only of blocks (which may leave them out): a file is good when every block it's in,
    /// and every one before it in its folder, is.
    ///
    /// - Throws: ``CabinetError/cancelled`` if the task is cancelled before every folder was checked.
    @concurrent
    func verify(options: CabinetExtractionOptions = .init()) async throws(CabinetError) -> [CabinetExtractionFailure] {
        let storage = storage, records = storage.records
        // Where each folder's last readable file ends: decoded that far.
        var ends = [Int](repeating: 0, count: storage.folders.count)
        for record in records where storage.failure(of: record) == nil {
            ends[Int(record.folder)] = max(ends[Int(record.folder)], record.size == 0 ? 0 : record.range.upperBound)
        }
        let folders = ends.indices.filter { ends[$0] > 0 }
        let memory = folders.reduce(0) { $0 + CabinetLayout.memory(of: storage.folders[$1]) }
        let workers = options.decoders(into: .memory, items: folders.count, memory: memory)
        struct Worker: ~Copyable {
            var reader: FolderReader
            let buffer = RawStorage(byteCount: 1 << 20)
            /// Folders that broke: where, and why.
            var breaks: [(folder: Int, at: Int, error: CabinetError)] = []
        }
        let hook = options.beforeVerify
        let sizes = ends
        let results = await forEachClaimed(folders.count, workers: workers, state: { Worker(reader: FolderReader(storage, readsWhole: true)) }) { index, worker in
            let folder = folders[index]
            if let hook { await hook(folder) }
            var position = 0
            do throws(CabinetError) {
                if Task.isCancelled { throw .cancelled }
                try worker.reader.start(folder)
                while position < sizes[folder] {
                    if Task.isCancelled { throw .cancelled }
                    let count = min(worker.buffer.byteCount, sizes[folder] - position)
                    // Unsafe: writes the buffer. Safe: this worker's alone.
                    try unsafe worker.buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(CabinetError) in
                        defer { position += output.byteCount }
                        try worker.reader.read(into: &output)
                    }
                }
            } catch {
                worker.breaks.append((folder, position, error))
            }
        } finish: { worker in worker.breaks }
        let breaks = results.flatMap(\.self)
        if breaks.contains(where: { $0.error == .cancelled }) { throw .cancelled }
        let broken = Dictionary(uniqueKeysWithValues: breaks.map { ($0.folder, $0) })
        var failures: [CabinetExtractionFailure] = []
        for (index, record) in records.enumerated() {
            var error = storage.failure(of: record)
            if error == nil, record.size > 0, let broke = broken[Int(record.folder)], record.range.upperBound > broke.at { error = broke.error }
            guard let error else { continue }
            let entry = entries[index]
            failures.append(CabinetExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path)))
        }
        return failures + storage.problemFailures
    }

    /// Reads entries' contents, writing nothing, in pieces of up to 1 MiB, on the calling task: each folder decoded once, up to
    /// the last entry asked for in it (again from its start only for an entry that begins before the last one ended).
    ///
    /// Entries come by folder and place in it, whatever order they're asked in; empty ones where their records put them.
    ///
    /// - Parameters:
    ///   - indices: Positions in ``entries``; repeated ones are read once.
    ///   - range: The part of each entry wanted (`nil`: all of it).
    ///   - verifies: Whether to report blocks' checks: ``Bytes/ContentCheck/checked`` for an entry read whole, or
    ///     ``Bytes/ContentCheck/noChecksum`` when a block it needed has none. (A block that fails its own always ends the read.)
    ///   - begin: Called with each entry's index before its bytes.
    ///   - piece: Called with each piece of the entry begun, valid during the call.
    ///   - end: Called after its bytes, with what checking them found.
    /// - Returns: Whether a call answered ``Bytes/ContentFlow/stop``.
    /// - Throws: ``CabinetError/cancelled``; the failure of an entry that can't be read, before or in the middle of its bytes.
    /// - Precondition: Every index is a position in ``entries``.
    func readContents(
        at indices: some Collection<Int>, range: Range<Int>? = nil, verifies: Bool = true,
        begin: (Int) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (Int, ContentCheck<CabinetError>) -> ContentFlow
    ) throws(CabinetError) -> Bool {
        let records = storage.records
        var selected = Array(indices)
        for index in selected {
            precondition(records.indices.contains(index), "an index of the archive's entries")
        }
        selected.sort { first, second in
            let one = records[first], other = records[second]
            return (one.folder, one.folderOffset, first) < (other.folder, other.folderOffset, second)
        }
        var reader = FolderReader(storage)
        let buffer = RawStorage(byteCount: 1 << 20)
        // Where decoding is (-1: in no folder), and the bytes decoded again so far for entries over one another.
        var folder = -1, position = 0, repeated = 0
        var previous = -1
        for index in selected where index != previous {
            previous = index
            if Task.isCancelled { throw .cancelled }
            let record = records[index], size = Int(record.size)
            var name: String { storage.path(of: index) }
            if let failure = storage.failure(of: record) { throw failure.named(name) }
            switch begin(index) {
            case .stop: return true
            case .skipEntry:
                if end(index, .skipped) == .stop { return true }
                continue
            case .continue: break
            }
            var window = ContentWindow(range: range, size: size)
            var outcome = ContentWindow.Outcome.continue
            if size > 0, !window.wantsBytes {
                outcome = .rangeEnd
            } else if size > 0 {
                do throws(CabinetError) {
                    let start = Int(record.folderOffset)
                    if Int(record.folder) != folder || position > start {
                        if Int(record.folder) == folder {
                            repeated += start
                            // Entries over one another were made to be; not to make a small cabinet read without end.
                            guard repeated <= 1 << 32 else { throw .invalidHeader("place in its folder (over too many other files)") }
                        }
                        folder = Int(record.folder)
                        position = 0
                        try reader.start(folder)
                    }
                    /// Decodes up to `count` more bytes into the buffer.
                    func decode(_ count: Int) throws(CabinetError) -> Int {
                        if Task.isCancelled { throw .cancelled }
                        let count = min(count, buffer.byteCount)
                        // Unsafe: writes the buffer. Safe: this read's alone, and no piece of it is out.
                        try unsafe buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(CabinetError) in try reader.read(into: &output) }
                        position += count
                        return count
                    }
                    while position < start {
                        _ = try decode(start - position)
                    }
                    var remaining = size
                    while remaining > 0, outcome == .continue {
                        let count = try decode(remaining)
                        remaining -= count
                        outcome = window.give(buffer.bytes(0..<count), to: piece)
                    }
                } catch {
                    throw error.named(name)
                }
            }
            let check = ContentCheck<CabinetError>.ending(outcome) { .wholeEntry(verifies: verifies, matched: reader.readUnchecked ? nil : true) { .cancelled } }
            guard let check else { return true }
            if end(index, check) == .stop { return true }
        }
        return false
    }
}
