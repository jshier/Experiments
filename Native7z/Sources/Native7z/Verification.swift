internal import Bytes
internal import BytesAsync
internal import Disk
internal import System

/// Decodes every folder and checks each entry's CRC, writing nothing (`7zz t`): folders in parallel, each by one worker
/// with its own coder objects and a 1 MiB buffer.
enum SevenZipVerifier {
    /// A worker's decoder, buffer, and what it found.
    struct Worker {
        let decoder: FolderDecoder
        let buffer = RawStorage(byteCount: 1 << 20)
        var failures: [SevenZipExtractionFailure] = []
        /// Whether a folder went unchecked (cancelled before or while it was decoded).
        var cancelled = false
    }

    /// The failures, in archive order.
    ///
    /// - Throws: ``SevenZipError/cancelled`` if a folder went unchecked because the task was cancelled.
    @concurrent
    static func verify(_ archive: ArchiveStorage, options: SevenZipExtractionOptions) async throws(SevenZipError) -> [SevenZipExtractionFailure] {
        let database = archive.database
        let index = FolderEntries(archive)
        let keptMemory = options.keptMemory
        // Models too large to keep take their share first (in the workers' arrival order: each worker decodes its
        // folder alone, so no order is owed), and are freed after their folder. Made only if a folder needs it.
        var needsBudget = false
        for folder in database.folders.indices where index.count(folder) > 0 {
            if FolderDecoder.memory(of: database.folders[folder], in: database).model > keptMemory {
                needsBudget = true
                break
            }
        }
        let budget = needsBudget ? AsyncByteBudget(capacity: options.decoderMemory) : nil
        let beforeVerify = options.beforeVerify
        // Workers by the work: no more than the folders with data, nor one per MiB they decode to (each worker makes
        // its own coders and a 1 MiB buffer). One per 256 KiB halved small archives' wall time for 44–47% more CPU and
        // 3.4x the syscalls: declined (RESULTS.md, 2026-12-12).
        let workers = min(options.maxDecoders ?? DiskDefaults.writers, max(1, index.foldersWithData), 1 + index.bytes >> 20)
        let results = await forEachClaimed(
            database.folders.count, workers: workers, state: { Worker(decoder: FolderDecoder(archive: archive)) },
            onCancel: { budget?.close() }
        ) { folder, worker in
            // Every folder is claimed after cancellation too: each one left is noted unchecked, at once.
            guard !Task.isCancelled else {
                worker.cancelled = true
                return
            }
            if let beforeVerify { await beforeVerify(folder) }
            // A folder no entry reads (a hostile header's) isn't decoded: no share for it.
            guard index.count(folder) > 0 else { return }
            let memory = FolderDecoder.memory(of: database.folders[folder], in: database)
            let budgeted = memory.model > keptMemory ? memory.total : 0
            if budgeted > 0, let budget {
                guard await budget.acquire(bytes: budgeted) else {
                    // Closed: cancelled.
                    worker.cancelled = true
                    return
                }
            }
            if !verify(folder, entries: index.entries(folder), archive: archive, worker: &worker) { worker.cancelled = true }
            if budgeted > 0, let budget {
                worker.decoder.releaseMemory()
                budget.release(budgeted)
            }
        } finish: { worker in
            (failures: worker.failures, cancelled: worker.cancelled)
        }
        options.decoderMemoryHeld?(budget?.largestHeld ?? 0)
        guard !results.contains(where: \.cancelled) else { throw .cancelled }
        var failures: [SevenZipExtractionFailure] = []
        for result in results {
            failures += result.failures
        }
        // In archive order (each worker's are in its folders' order already).
        if results.count > 1 { failures.sort { $0.entry.index < $1.entry.index } }
        return failures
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

        func entries(_ folder: Int) -> ArraySlice<Int> {
            all[starts[folder]..<starts[folder + 1]]
        }
    }

    /// One folder: its entries' failures, appended to the worker's.
    ///
    /// - Returns: `false` if the task was cancelled before the folder was checked (its failures so far are dropped).
    private static func verify(_ folder: Int, entries: ArraySlice<Int>, archive: ArchiveStorage, worker: inout Worker) -> Bool {
        var failures: [SevenZipExtractionFailure] = []
        let encrypted = archive.blamesPassword(archive.database.folders[folder].isEncrypted)
        func fail(_ index: Int, _ error: SevenZipError) {
            let entry = archive.entries[index]
            failures.append(SevenZipExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path, encrypted: encrypted)))
        }
        let buffer = worker.buffer
        let stream: any ByteStream
        do throws(SevenZipError) {
            stream = try worker.decoder.start(folder)
        } catch {
            for index in entries {
                fail(index, error)
            }
            worker.failures += failures
            return true
        }
        var position = 0
        // A slice: its indices are the flat array's.
        for offset in entries.indices {
            let entry = archive.entries[entries[offset]]
            do throws(SevenZipError) {
                // Bytes before the entry (no other entry's: the folder's substreams are back to back).
                try skip(entry.folderOffset - position, stream: stream, buffer: buffer)
                position = entry.folderOffset
                var crc: UInt32 = 0
                var remaining = Int(entry.size)
                while remaining > 0 {
                    // A buffer at a time: a large folder stops soon after its task is cancelled.
                    if Task.isCancelled { throw .cancelled }
                    let count = min(remaining, buffer.byteCount)
                    // Unsafe: the buffer's bytes, to decode into. Safe: `count` is within it, and the worker owns it.
                    let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
                        while output.freeCapacity > 0, try stream.read(into: &output) {}
                        return output.byteCount
                    }
                    guard read == count else { throw .decoding(.insufficientData, "") }
                    crc = CRC32.checksum(buffer.bytes(0..<count), continuing: crc)
                    remaining -= count
                    position += count
                }
                if let expected = entry.crc, expected != crc { throw .crcMismatch("", expected: expected, actual: crc) }
            } catch {
                if error == .cancelled { return false }
                // The rest of the folder can't be read past a decoding failure.
                for later in entries[offset...] {
                    fail(later, error)
                    if case .crcMismatch = error { break }
                }
                if case .crcMismatch = error { continue }
                break
            }
        }
        worker.failures += failures
        return true
    }

    private static func skip(_ count: Int, stream: any ByteStream, buffer: RawStorage) throws(SevenZipError) {
        var remaining = count
        while remaining > 0 {
            if Task.isCancelled { throw .cancelled }
            let chunk = min(remaining, buffer.byteCount)
            // Unsafe: the buffer's bytes, to decode into. Safe: `chunk` is within it, and the worker owns it.
            let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<chunk) { output throws(SevenZipError) -> Int in
                while output.freeCapacity > 0, try stream.read(into: &output) {}
                return output.byteCount
            }
            guard read == chunk else { throw .decoding(.insufficientData, "") }
            remaining -= chunk
        }
    }
}
