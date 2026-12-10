internal import Bytes
internal import BytesCrypto
internal import Disk

/// Where Disk's writers get entries' bytes.
///
/// - A stored file is written straight from the mapped volumes, a part at a time, each checksummed just before it's
///   written.
/// - A compressed file alone in its stream, up to the writer's buffer, is decoded by its writer into the writer's
///   buffer (its decoder reused for every such file) and written a buffer at a time. One of unknown size may fill its
///   whole window: those take their window from the writers' own ``DecoderBudget`` first.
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
            if pieceIndex < data.pieces.upperBound - 1, piece.check >= 0, !Self.matches(piece, catalog.checks[Int(piece.check)], archive) {
                throw .source(.packedChecksumMismatch("", volume: archive.volumePaths[Int(piece.volume)].string))
            }
            var position = piece.range.lowerBound
            while position < piece.range.upperBound, left > 0 {
                let count = min(Self.storedPieceSize, piece.range.upperBound - position, left)
                // Unsafe: the mapping's bytes for the part. Safe: ranges were checked against the volume's size when its
                // header was read; the archive keeps the mapping alive past this write.
                let bytes = unsafe RawSpan(_unsafeBytes: archive.volumes[Int(piece.volume)].buffer(position..<(position + count)))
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

    static func matches(_ piece: Piece, _ check: Piece.Check, _ archive: ArchiveStorage) -> Bool {
        archive.withBytes(volume: Int(piece.volume), piece.range) { bytes -> Bool in
            switch check {
            case let .crc(expected): CRC32.checksum(bytes) == expected
            case let .blake2sp(expected): Array(BLAKE2spDigest.of(bytes)) == expected
            }
        }
    }

    /// A compressed file alone in its stream, decoded by its writer a buffer at a time.
    private nonisolated(nonsending) func writeDecoded(_ index: Int, writer: Int, to output: inout FileOutput) async throws(EntryError<RarError>) {
        let archive = state.archive
        if let error = archive.failure(of: index) { throw .source(error) }
        let slot = state.slot(writer)
        let buffer = slot.buffer()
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
            if window > StreamWorkers.keptWindow { slot.reader = DataReader(archive: archive, probe: state.probe) }
        }
        do throws(RarError) {
            try slot.reader.start(index, continuing: false)
        } catch {
            throw .source(error)
        }
        var more = true
        while more {
            let count: Int
            do throws(RarError) {
                buffer.reuse(buffer.byteCount)
                // Unsafe: an output span over the writer's own buffer. Safe: only this writer uses its slot, one file at a
                // time; the bytes are written before the buffer is reused.
                count = try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { space throws(RarError) -> Int in
                    while space.freeCapacity > 0 {
                        more = try slot.reader.read(into: &space)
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
        }
        do throws(RarError) {
            try checksum.check()
        } catch {
            throw .source(error)
        }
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
        do throws(RarError) {
            try checksum.check()
        } catch {
            throw .source(error)
        }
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

/// A BLAKE2sp digest as bytes.
enum BLAKE2spDigest {
    static func of(_ bytes: RawSpan) -> [UInt8] {
        let digest = BLAKE2sp.hash(bytes)
        return (0..<32).map { digest[$0] }
    }
}

/// A writer's decoding kit: its reader (the decoder made once) and a buffer made on its first decoded file.
///
/// `@unchecked Sendable`: shared through ``SourceState``, but used only by its writer (Disk's `FileOutput.writerIndex`),
/// one job at a time.
final class WriterSlot: @unchecked Sendable {
    var reader: DataReader
    private var storage: RawStorage?

    init(archive: ArchiveStorage, probe: ExtractionProbe?) {
        reader = DataReader(archive: archive, probe: probe)
    }

    /// The writer's buffer, made (at its full size, touched only as far as files reach) on first use.
    func buffer() -> RawStorage {
        if let storage { return storage }
        let made = RawStorage(byteCount: RarContentSource.writerBufferSize)
        storage = made
        return made
    }
}

/// What the source's writers share: the archive, a decoding kit per writer, and their decoders' memory budget.
final class SourceState: Sendable {
    let archive: ArchiveStorage
    private let slots: [WriterSlot]
    let beforeWrite: (@Sendable (Int) async -> Void)?
    let probe: ExtractionProbe?
    /// The windows of files of unknown size the writers decode (the stream workers have their own budget: a writer
    /// waiting on theirs could hold up the files they need written).
    let windows: DecoderBudget

    init(archive: ArchiveStorage, writers: Int, options: RarExtractionOptions) {
        self.archive = archive
        probe = options.probe
        slots = (0..<max(1, writers)).map { _ in WriterSlot(archive: archive, probe: options.probe) }
        beforeWrite = options.beforeWrite
        windows = DecoderBudget(capacity: options.decoderMemory, probe: options.probe)
    }

    func slot(_ index: Int) -> WriterSlot {
        precondition(index >= 0 && index < slots.count, "a writer index beyond the extraction's writers")
        return slots[index]
    }
}
