internal import Bytes
internal import BytesAsync
internal import Disk

/// Where Disk's writers get entries' bytes.
///
/// - A stored file is written straight from the mapped volumes, a part at a time, each checksummed just before it's
///   written.
/// - A compressed file alone in its stream, up to the writer's buffer, is decoded by its writer into the writer's
///   buffer (its decoder reused for every such file) and written a buffer at a time. One of unknown size may fill its
///   whole window: those take their window from the writers' own budget first (``SourceState/windows``).
/// - A file of a solid stream (or a large one) is written from its stream's chunks as the stream worker decodes them
///   (``StreamTable``), each chunk given back once written.
/// - A file copy isn't written here: Disk copies it from the destination after the writers (`Planner.fileCopy`).
///
/// The checksum is checked after the file's last write: Disk finishes a file only once `write` returns, so a file that
/// fails its check is removed.
struct RarContentSource: ContentSource {
    typealias Failure = RarError

    struct Contents: Sendable {
        enum Kind: UInt8, Sendable {
            case empty
            case stored
            case decoded
            case streamed
        }

        let kind: Kind
        /// The entry written.
        let entry: Int32
        /// The stream's table (streamed), else `nil`.
        let table: StreamTable?
        /// The file's index in its table (streamed).
        let file: Int32
    }

    /// The writer's buffer: the largest file a writer decodes, and the unit it writes in.
    static let writerBufferSize = 8 << 20
    /// Stored files are written in pieces of at most this size, each checksummed first.
    static let storedPieceSize = 8 << 20

    let state: SourceState

    init(archive: ArchiveStorage, writers: Int, options: RarExtractionOptions = .init()) {
        state = SourceState(archive: archive, writers: writers, options: options)
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<RarError>) {
        if let beforeWrite = state.beforeWrite { await beforeWrite(Int(contents.entry)) }
        let index = Int(contents.entry)
        do throws(EntryError<RarError>) {
            switch contents.kind {
            case .empty:
                return
            case .stored:
                try await writeStored(index, to: &output)
            case .decoded:
                try await writeDecoded(index, writer: output.writerIndex, to: &output)
            case .streamed:
                try await writeStreamed(index, table: contents.table!, file: Int(contents.file), to: &output)
            }
        } catch {
            switch error {
            case .disk: throw error
            case let .source(failure): throw .source(failure.named(state.archive.catalog.path(index)))
            }
        }
    }

    func release(_ contents: Contents) {
        if contents.kind == .streamed { contents.table!.releaseAll(file: Int(contents.file)) }
    }

    // MARK: The ways

    /// A stored file: straight from the mapping, part by part.
    private nonisolated(nonsending) func writeStored(_ index: Int, to output: inout FileOutput) async throws(EntryError<RarError>) {
        let archive = state.archive
        let catalog = archive.catalog
        let data = catalog.data(index)
        var checksum = DataChecksum(catalog, index)
        var left = catalog.size(index).map { Int(clamping: $0) } ?? data.packedSize
        for pieceIndex in data.pieces where left > 0 {
            let piece = catalog.pieces[pieceIndex]
            // Each part but the last is checked against its recorded packed checksum before any of it is written.
            if pieceIndex < data.pieces.upperBound - 1, !archive.pieceMatches(pieceIndex) {
                throw .source(.packedChecksumMismatch("", volume: archive.volumes[Int(piece.volume)].path.string))
            }
            // The span borrows the mapping (`volume`, which the archive keeps alive too); ranges were checked against
            // the volume's size when its header was read.
            let volume = archive.volumes[Int(piece.volume)].file
            var position = piece.range.lowerBound
            while position < piece.range.upperBound, left > 0 {
                let count = min(Self.storedPieceSize, piece.range.upperBound - position, left)
                let bytes = volume.bytes.extracting(position..<(position + count))
                checksum.update(bytes)
                try await Self.write(bytes, to: &output)
                position += count
                left -= count
            }
        }
        do throws(RarError) {
            try checksum.check()
        } catch {
            throw .source(error)
        }
    }

    /// A compressed file alone in its stream, decoded by its writer a buffer at a time.
    private nonisolated(nonsending) func writeDecoded(_ index: Int, writer: Int, to output: inout FileOutput) async throws(EntryError<RarError>) {
        let archive = state.archive
        if let error = archive.failure(of: index) { throw .source(error) }
        let slot = state.kits.slot(writer: writer)
        let buffer = slot.value.buffer
        var checksum = DataChecksum(archive.catalog, index)
        // A file of unknown size may fill its window: its share of the writers' budget first. (One of known size, at
        // most the buffer, touches no more of its window than its size and the decoder's last write-outs.)
        let window = archive.catalog.data(index).dictionarySize
        let budgeted = archive.catalog.size(index) == nil ? max(window, 1 << 18) + ExtractionLayout.decoderOverhead : 0
        if budgeted > 0 {
            guard await state.windows.acquire(bytes: budgeted) else { throw .source(.cancelled) }
        }
        defer {
            if budgeted > 0 { state.windows.release(budgeted) }
            // A large window goes back with the file.
            if window > StreamWorkers.keptWindow { slot.value.reader.releaseMemory() }
        }
        do throws(RarError) {
            try slot.value.reader.start(index, continuing: false)
        } catch {
            throw .source(error)
        }
        var more = true
        while more {
            let count: Int
            do throws(RarError) {
                // Only what the last fill gave back (nothing, after one under the resident floor).
                if slot.value.givenBack > 0 {
                    buffer.reuse(slot.value.givenBack)
                    slot.value.givenBack = 0
                }
                // Unsafe: an output span over the writer's own buffer. Safe: only this writer uses its slot, one file at a
                // time; the bytes are written before the buffer is reused.
                count = try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { space throws(RarError) -> Int in
                    while space.freeCapacity > 0 {
                        more = try slot.value.reader.read(into: &space)
                        if !more { break }
                    }
                    return space.byteCount
                }
            } catch {
                throw .source(error)
            }
            guard count > 0 else { break }
            let bytes = buffer.bytes(0..<count)
            checksum.update(bytes)
            try await Self.write(bytes, to: &output)
            buffer.giveBack(count)
            slot.value.givenBack = count
        }
        try await Self.finish(checksum, overrun: slot.value.reader.overrun, to: &output)
    }

    /// A file of a stream decoded by a stream worker: each chunk it overlaps, as it's decoded.
    private nonisolated(nonsending) func writeStreamed(
        _ index: Int, table: StreamTable, file: Int, to output: inout FileOutput
    ) async throws(EntryError<RarError>) {
        var checksum = DataChecksum(state.archive.catalog, index)
        let start = table.fileStarts[file], end = table.fileStarts[file + 1]
        var chunk = table.chunk(containing: start)
        var position = start
        // An empty file waits for the chunk where it starts: its data (none) is decoded by then, and any failure known.
        var first = true
        reading: while position < end || first {
            first = false
            switch await table.wait(for: chunk) {
            case let .failed(error):
                throw .source(table.failure(of: file) ?? error)
            case .passed:
                // Resolved without this file: it's empty, or its data ended before this chunk.
                if let failure = table.failure(of: file) { throw .source(failure) }
                if position < table.dataEnd(of: file) { throw .source(.cancelled) }
                break reading
            case let .buffer(buffer):
                // Failed before this chunk was published (the stream broke in it): none of it is written.
                if let failure = table.failure(of: file) { throw .source(failure) }
                let storage = table.pool.storage(buffer)
                let chunkStart = table.chunkStart(chunk), chunkEnd = table.chunkStart(chunk + 1)
                // The file's data may end in this chunk, before its size (known now the chunk is published).
                let to = min(table.dataEnd(of: file), chunkEnd, end)
                if to > position {
                    let bytes = storage.bytes((position - chunkStart)..<(to - chunkStart))
                    checksum.update(bytes)
                    try await Self.write(bytes, to: &output)
                }
                table.release(file: file, through: chunk)
                if to < min(chunkEnd, end) || to == end { break reading }
                position = to
                chunk += 1
            }
        }
        if let failure = table.failure(of: file) { throw .source(failure) }
        try await Self.finish(checksum, overrun: table.overrun(of: file), to: &output)
    }

    /// Checks a decoded file's checksum over its data and `overrun` (what the decoder wrote past its size), then writes
    /// the overrun after the data, as unrar does (``Overrun``): Disk takes it for a file planned without a size, and
    /// refuses it for a checksummed one, held to its header's size, which then fails rather than being written short.
    private nonisolated(nonsending) static func finish(
        _ checksum: DataChecksum, overrun: Overrun, to output: inout FileOutput
    ) async throws(EntryError<RarError>) {
        do throws(RarError) {
            try checksum.check(overrun: overrun)
        } catch {
            throw .source(error)
        }
        guard overrun.count > 0 else { return }
        try await write(overrun.bytes.span.bytes, to: &output)
    }

    @inline(__always)
    private nonisolated(nonsending) static func write(_ bytes: RawSpan, to output: inout FileOutput) async throws(EntryError<RarError>) {
        do throws(DiskError) {
            try await output.write(bytes)
        } catch {
            throw .disk(error)
        }
    }
}

/// A writer's decoding kit, made on its first decoded file: its reader (the decoder made once) and its buffer (at its
/// full size, touched only as far as files reach).
struct WriterKit: ~Copyable {
    var reader: DataReader
    let buffer = RawStorage(byteCount: RarContentSource.writerBufferSize)
    /// How much of the buffer the last fill gave back (`RawStorage.giveBack`): what the next fill takes back with
    /// `reuse` first. Pairing them keeps files under the resident floor (most of them) free of `madvise` calls.
    var givenBack = 0
}

/// What the source's writers share: the archive, a decoding kit per writer, and their decoders' memory budget.
final class SourceState: Sendable {
    let archive: ArchiveStorage
    /// Each writer's kit (Disk's `FileOutput.writerIndex`).
    let kits: WriterLocal<WriterKit>
    let beforeWrite: (@Sendable (Int) async -> Void)?
    let probe: ExtractionProbe?
    /// The windows of files of unknown size the writers decode, in arrival order (the stream workers have their own
    /// budget: a writer waiting on theirs could hold up the files they need written).
    let windows: AsyncByteBudget

    init(archive: ArchiveStorage, writers: Int, options: RarExtractionOptions) {
        self.archive = archive
        probe = options.probe
        let maximumDictionarySize = options.maximumDictionarySize, probe = options.probe
        kits = WriterLocal(writers: writers) {
            WriterKit(reader: DataReader(archive: archive, maximumDictionarySize: maximumDictionarySize, probe: probe))
        }
        beforeWrite = options.beforeWrite
        windows = AsyncByteBudget(capacity: options.decoderMemory)
    }
}
