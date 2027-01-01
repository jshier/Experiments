internal import Bytes
internal import BytesAsync
internal import Disk

/// Where Disk's writers get entries' bytes.
///
/// - A small file alone in its folder is decoded by its writer, whole, into the writer's buffer (its own coder objects,
///   reused for every such file), then written in one call: no copy, and nothing allocated per file. A folder whose
///   model is too large to keep (a PPMd model over 16 MiB) takes a share of the writers' decoder budget first, and
///   frees the model after.
/// - A file stored with the Copy coder alone is written straight from the mapped archive, in 8 MiB pieces, each
///   checksummed just before it's written.
/// - A file in a segmented folder (a solid folder's, or a large file's) is written from its folder's chunks as the
///   folder's workers decode them (``FolderTable``), each chunk given back once written.
///
/// The CRC is checked after the file's last write: Disk finishes a file only once `write` returns, so a file that fails
/// its check is removed. Failures in an encrypted folder are ``SevenZipError/incorrectPassword(_:)`` until the password
/// is verified.
struct SevenZipContentSource: ContentSource {
    typealias Failure = SevenZipError

    struct Contents: Sendable {
        enum Kind: UInt8, Sendable {
            /// No data.
            case empty
            /// Decoded by the writer: the entry's folder holds it alone.
            case decoded
            /// Copied from the mapping: the folder is the Copy coder over one pack stream.
            case stored
            /// From its folder's table.
            case segmented
        }

        let kind: Kind
        let entry: Int32
        /// The folder's table (segmented), else `nil`.
        let table: FolderTable?
        /// The entry's substream within its folder (segmented).
        let substream: Int32
        /// Where its bytes start in the archive (stored).
        let offset: Int
    }

    /// The largest file a writer decodes whole into its buffer.
    static let writerBufferSize = 8 << 20
    /// Stored files larger than this are written in pieces of this size, each checksummed first.
    static let storedPieceSize = 8 << 20

    let state: SourceState

    init(archive: ArchiveStorage, writers: Int, options: SevenZipExtractionOptions) {
        state = SourceState(archive: archive, writers: writers, options: options)
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        if let beforeWrite = state.beforeWrite { await beforeWrite(Int(contents.entry)) }
        let entry = state.archive.entries[Int(contents.entry)]
        let encrypted = state.archive.blamesPassword(entry.isEncrypted)
        do throws(EntryError<SevenZipError>) {
            switch contents.kind {
            case .empty:
                return
            case .decoded:
                try await writeDecoded(entry, to: &output)
            case .stored:
                try await writeStored(entry, offset: contents.offset, to: &output)
            case .segmented:
                try await writeSegmented(entry, table: contents.table!, substream: Int(contents.substream), to: &output)
            }
        } catch {
            switch error {
            case .disk: throw error
            case let .source(failure): throw .source(failure.named(entry.path, encrypted: encrypted))
            }
        }
    }

    func release(_ contents: Contents) {
        // A file's chunks, whether it was written, failed, or was dropped or superseded as a duplicate.
        if contents.kind == .segmented { contents.table!.releaseAll(file: Int(contents.substream)) }
    }

    // MARK: The three ways

    /// A small file alone in its folder: decoded whole into the writer's buffer, then written.
    private nonisolated(nonsending) func writeDecoded(_ entry: SevenZipEntry, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        let slot = state.kits.slot(for: output)
        let decoder = slot.value.decoder
        let buffer = slot.value.buffer()
        let size = Int(entry.size)
        // A model too large to keep (PPMd's is allocated whole, whatever the file's size): its share of the writers'
        // budget first, its memory given back with it after the file.
        let memory = FolderDecoder.memory(of: state.archive.database.folders[entry.folder], in: state.archive)
        let budgeted = memory.model > state.keptMemory ? memory.total : 0
        if budgeted > 0 {
            guard await state.writersBudget.acquire(bytes: budgeted) else { throw .source(.cancelled) }
        }
        defer {
            if budgeted > 0 {
                decoder.releaseMemory()
                state.writersBudget.release(budgeted)
            }
        }
        let decoded: Int
        do throws(SevenZipError) {
            let stream = try decoder.start(entry.folder)
            buffer.reuse(size)
            decoded = try unsafe buffer.withOutputRawSpan(overwriting: 0..<size) { space throws(SevenZipError) -> Int in
                try stream.fill(&space)
                return space.byteCount
            }
        } catch {
            throw .source(error)
        }
        guard decoded == size else { throw .source(.sizeMismatch("", expected: UInt64(size), actual: UInt64(decoded))) }
        let bytes = buffer.bytes(0..<size)
        let crc = CRC32.checksum(bytes)
        try await Self.write(bytes, to: &output)
        buffer.giveBack(size)
        try Self.check(entry, crc: crc)
    }

    /// A stored file: straight from the mapping (each volume's part of it, in a set).
    private nonisolated(nonsending) func writeStored(_ entry: SevenZipEntry, offset: Int, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        let size = Int(entry.size)
        let parts = state.archive.parts
        var crc: UInt32 = 0
        var position = offset
        let end = offset + size
        var readAhead = MappedFile.ReadAhead(readsWhole: state.readsWhole)
        while position < end {
            // What's read ahead: this file's bytes to its end (a large one's), or the archive's.
            readAhead.advance(parts, from: position, to: end)
            let run = parts.run(at: position..<min(position + Self.storedPieceSize, end))
            // Unsafe: the mapping's bytes for the piece (pack streams are checked against the archive's size when the
            // header is read). Safe: `run` keeps the mapping alive past this write.
            let piece = unsafe RawSpan(_unsafeBytes: run.file.buffer(run.range))
            crc = CRC32.checksum(piece, continuing: crc)
            try await Self.write(piece, to: &output)
            position += run.range.count
        }
        try Self.check(entry, crc: crc)
    }

    /// A file of a segmented folder: each chunk it overlaps, as it's decoded.
    private nonisolated(nonsending) func writeSegmented(
        _ entry: SevenZipEntry, table: FolderTable, substream: Int, to output: inout FileOutput
    ) async throws(EntryError<SevenZipError>) {
        let start = table.fileStarts[substream], end = table.fileStarts[substream + 1]
        guard end > start else { return try Self.check(entry, crc: 0) }
        if end - start >= state.leastUnorderedFile, table.hasLongRun(file: substream), output.takesAnyOrder() {
            return try await writeInAnyOrder(entry, table: table, substream: substream, to: &output)
        }
        var index = table.chunk(containing: start)
        var position = start
        var crc: UInt32 = 0
        while position < end {
            switch await table.wait(for: index) {
            case let .failed(error):
                throw .source(error)
            case let .buffer(buffer):
                let storage = table.pool.storage(buffer)
                let chunkStart = table.chunkStarts[index]
                let to = min(end, table.chunkStarts[index + 1])
                let bytes = storage.bytes((position - chunkStart)..<(to - chunkStart))
                crc = CRC32.checksum(bytes, continuing: crc)
                try await Self.write(bytes, to: &output)
                table.release(file: substream, through: index)
                position = to
                index += 1
            }
        }
        try Self.check(entry, crc: crc)
    }

    /// A large file of a segmented folder: each chunk where it belongs, as soon as it's decoded, its checksum put together at the end.
    private nonisolated(nonsending) func writeInAnyOrder(
        _ entry: SevenZipEntry, table: FolderTable, substream: Int, to output: inout FileOutput
    ) async throws(EntryError<SevenZipError>) {
        let start = table.fileStarts[substream], end = table.fileStarts[substream + 1]
        let chunks = table.beginAnyOrder(file: substream)
        /// What's the file's of a chunk, in the folder.
        func part(_ index: Int) -> Range<Int> { max(start, table.chunkStarts[index])..<min(end, table.chunkStarts[index + 1]) }
        var checksums = [UInt32](repeating: 0, count: chunks.count)
        for _ in chunks {
            let (index, chunk) = await table.takeAny(file: substream)
            switch chunk {
            case let .failed(error): throw .source(error)
            case let .buffer(buffer):
                let part = part(index), chunkStart = table.chunkStarts[index]
                let bytes = table.pool.storage(buffer).bytes((part.lowerBound - chunkStart)..<(part.upperBound - chunkStart))
                checksums[index - chunks.lowerBound] = CRC32.checksum(bytes)
                do throws(DiskError) {
                    try await output.write(bytes, at: part.lowerBound - start)
                } catch {
                    throw .disk(error)
                }
                table.giveBack(index, file: substream)
            }
        }
        var crc: UInt32 = 0
        for index in chunks {
            crc = CRC32.combine(crc, checksums[index - chunks.lowerBound], secondLength: part(index).count)
        }
        try Self.check(entry, crc: crc)
    }

    @inline(__always)
    private nonisolated(nonsending) static func write(_ bytes: RawSpan, to output: inout FileOutput) async throws(EntryError<SevenZipError>) {
        do throws(DiskError) {
            try await output.write(bytes)
        } catch {
            throw .disk(error)
        }
    }

    /// The entry's CRC, after its last write.
    @inline(__always)
    private static func check(_ entry: SevenZipEntry, crc: UInt32) throws(EntryError<SevenZipError>) {
        if let expected = entry.crc, expected != crc { throw .source(.crcMismatch("", expected: expected, actual: crc)) }
    }
}

/// A writer's decoding kit, made on its first decoded file (Disk's `WriterLocal`: used only by its writer): its coder
/// objects, and a buffer.
struct WriterKit {
    let decoder: FolderDecoder
    private var storage: RawStorage?

    init(archive: ArchiveStorage, readsWhole: Bool) {
        decoder = FolderDecoder(archive: archive, readsWhole: readsWhole)
    }

    /// The writer's buffer, made (at its full size, touched only as far as files reach) on first use.
    mutating func buffer() -> RawStorage {
        if let storage { return storage }
        let made = RawStorage(byteCount: SevenZipContentSource.writerBufferSize)
        storage = made
        return made
    }
}

/// What the source's writers share: the archive, a decoding kit per writer, and their budget for large models. (Entries
/// that are one item are Disk's to order: a later one waits for or supersedes the earlier.)
final class SourceState: Sendable {
    let archive: ArchiveStorage
    /// ``SevenZipExtractionOptions/readsWhole``.
    let readsWhole: Bool
    /// A kit per writer, made on its first decoded file.
    let kits: WriterLocal<WriterKit>
    /// The writers' decoder memory for models over ``FolderDecoder/keptMemory`` (``SevenZipExtractionOptions/decoderMemory``;
    /// the folder workers have their own, granted in segment order).
    let writersBudget: AsyncByteBudget
    /// ``SevenZipExtractionOptions/keptMemory``.
    let keptMemory: Int
    /// ``SevenZipExtractionOptions/leastUnorderedFile``.
    let leastUnorderedFile: Int
    /// ``SevenZipExtractionOptions/beforeWrite``.
    let beforeWrite: (@Sendable (Int) async -> Void)?

    init(archive: ArchiveStorage, writers: Int, options: SevenZipExtractionOptions) {
        self.archive = archive
        let readsWhole = options.readsWhole
        self.readsWhole = readsWhole
        kits = WriterLocal(writers: writers) { WriterKit(archive: archive, readsWhole: readsWhole) }
        writersBudget = AsyncByteBudget(capacity: options.decoderMemory)
        leastUnorderedFile = options.leastUnorderedFile
        keptMemory = options.keptMemory
        beforeWrite = options.beforeWrite
    }
}
