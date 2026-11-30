internal import Bytes
internal import BytesAsync
internal import Disk
internal import System

/// Decodes every folder and checks each entry's CRC, writing nothing (`7zz t`): folders in parallel, each by one task
/// with its own coder objects and a 1 MiB buffer.
enum SevenZipVerifier {
    @concurrent
    static func verify(_ archive: ArchiveStorage, options: SevenZipExtractionOptions) async -> [SevenZipExtractionFailure] {
        let database = archive.database
        // Each folder's entries with data, in order.
        var entriesByFolder = [[Int]](repeating: [], count: database.folders.count)
        for entry in archive.entries where entry.hasData {
            entriesByFolder[entry.folder].append(entry.index)
        }
        let byFolder = entriesByFolder
        let next = RelaxedCounter()
        let workers = max(1, min(options.maxDecoders ?? DiskDefaults.writers, database.folders.count))
        let collected = await withTaskGroup(of: [SevenZipExtractionFailure].self) { group in
            for _ in 0..<workers {
                group.addTask {
                    let decoder = FolderDecoder(archive: archive)
                    let buffer = RawStorage(byteCount: 1 << 20)
                    var failures: [SevenZipExtractionFailure] = []
                    while true {
                        if Task.isCancelled { return failures }
                        guard let folder = next.claim(below: database.folders.count) else { return failures }
                        failures += verify(folder, entries: byFolder[folder], archive: archive, decoder: decoder, buffer: buffer)
                    }
                }
            }
            var all: [SevenZipExtractionFailure] = []
            for await failures in group {
                all += failures
            }
            return all
        }
        return collected.sorted { $0.entry.index < $1.entry.index }
    }

    /// One folder: its entries' failures.
    private static func verify(
        _ folder: Int, entries: [Int], archive: ArchiveStorage, decoder: FolderDecoder, buffer: RawStorage
    ) -> [SevenZipExtractionFailure] {
        guard !entries.isEmpty else { return [] }
        var failures: [SevenZipExtractionFailure] = []
        let encrypted = archive.blamesPassword(archive.database.folders[folder].isEncrypted)
        func fail(_ index: Int, _ error: SevenZipError) {
            let entry = archive.entries[index]
            failures.append(SevenZipExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path, encrypted: encrypted)))
        }
        let stream: any ByteStream
        do throws(SevenZipError) {
            stream = try decoder.start(folder)
        } catch {
            for index in entries {
                fail(index, error)
            }
            return failures
        }
        var position = 0
        for (offset, index) in entries.enumerated() {
            let entry = archive.entries[index]
            do throws(SevenZipError) {
                // Bytes before the entry (no other entry's: the folder's substreams are back to back).
                try skip(entry.folderOffset - position, stream: stream, buffer: buffer)
                position = entry.folderOffset
                var crc: UInt32 = 0
                var remaining = Int(entry.size)
                while remaining > 0 {
                    let count = min(remaining, buffer.byteCount)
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
                // The rest of the folder can't be read past a decoding failure.
                for later in entries[offset...] {
                    fail(later, error)
                    if case .crcMismatch = error { break }
                }
                if case .crcMismatch = error { continue }
                return failures
            }
        }
        return failures
    }

    private static func skip(_ count: Int, stream: any ByteStream, buffer: RawStorage) throws(SevenZipError) {
        var remaining = count
        while remaining > 0 {
            let chunk = min(remaining, buffer.byteCount)
            let read = try unsafe buffer.withOutputRawSpan(overwriting: 0..<chunk) { output throws(SevenZipError) -> Int in
                while output.freeCapacity > 0, try stream.read(into: &output) {}
                return output.byteCount
            }
            guard read == chunk else { throw .decoding(.insufficientData, "") }
            remaining -= chunk
        }
    }
}
