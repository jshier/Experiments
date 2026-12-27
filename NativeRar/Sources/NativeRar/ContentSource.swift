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
        let isChecked: Bool
        do throws(EntryError<RarError>) {
            switch contents.kind {
            case .empty:
                return
            case .stored:
                isChecked = try await writeStored(index, to: &output)
            case .decoded:
                isChecked = try await writeDecoded(index, writer: output.writerIndex, to: &output)
            case .streamed:
                isChecked = try await writeStreamed(index, table: contents.table!, file: Int(contents.file), to: &output)
            }
        } catch {
            switch error {
            case .disk: throw error
            case let .source(failure):
                throw .source(state.archive.blamingPassword(failure.named(state.archive.catalog.path(index)), index: index))
            }
        }
        // (A skipped file's checksum isn't known: it proves no password.)
        if isChecked { state.archive.checked(index) }
    }

    func release(_ contents: Contents) {
        if contents.kind == .streamed { contents.table!.releaseAll(file: Int(contents.file)) }
    }

    // MARK: The ways

    // Each returns whether it read and checked the whole file: `false` for one Disk skips (something kept there, `.skip`:
    // `FileOutput.isSkipped`) with more to read, which stops there.

    /// A stored file: straight from the mapping, part by part.
    private nonisolated(nonsending) func writeStored(_ index: Int, to output: inout FileOutput) async throws(EntryError<RarError>) -> Bool {
        let archive = state.archive
        let catalog = archive.catalog
        let data = catalog.data(index)
        var checksum = archive.checksum(index)
        defer { checksum.wipe() }
        var left = catalog.size(index).map { Int(clamping: $0) } ?? data.packedSize
        for pieceIndex in data.pieces where left > 0 {
            let piece = catalog.pieces[pieceIndex]
            // The span borrows the mapping (`volume`, which the archive keeps alive too); ranges were checked against
            // the volume's size when its header was read.
            let volume = archive.files[Int(piece.volume)]
            // The part's packed checksum, over its bytes as they're written: a mismatch is a warning.
            var pieceCheck = archive.pieceChecksum(pieceIndex)
            var position = piece.range.lowerBound
            while position < piece.range.upperBound, left > 0 {
                let count = min(Self.storedPieceSize, piece.range.upperBound - position, left)
                let bytes = volume.bytes.extracting(position..<(position + count))
                checksum.update(bytes)
                pieceCheck.update(bytes)
                try await Self.write(bytes, to: &output)
                position += count
                left -= count
                if left > 0, output.isSkipped { return false }
            }
            if position == piece.range.upperBound, !pieceCheck.matches() {
                state.packedChecks.record(entry: index, piece: pieceIndex)
            }
        }
        try rethrowing(as: EntryError<RarError>.source) { () throws(RarError) in try checksum.check() }
        return true
    }

    /// A compressed file alone in its stream, decoded by its writer a buffer at a time.
    private nonisolated(nonsending) func writeDecoded(_ index: Int, writer: Int, to output: inout FileOutput) async throws(EntryError<RarError>) -> Bool {
        let archive = state.archive
        if let error = archive.failure(of: index) { throw .source(error) }
        let slot = state.kits.slot(writer: writer)
        let buffer = slot.value.buffer
        var checksum = archive.checksum(index)
        defer { checksum.wipe() }
        // A file of unknown size may fill its window: its share of the writers' budget first. (One of known size, at
        // most the buffer, touches no more of its window than its size and the decoder's last write-outs.) A PPMd
        // model (RAR 2.9's, up to 256 MiB) is taken from the budget whatever the size.
        let data = archive.catalog.data(index)
        let window = data.dictionarySize
        var model = state.budgetsPeekedModel ? archive.ppmdModel(index) : 0
        let base = archive.catalog.size(index) == nil ? max(window, 1 << 18) + ExtractionLayout.decoderOverhead : 0
        var budgeted = base + model
        if budgeted > 0 {
            guard await state.windows.acquire(bytes: budgeted) else { throw .source(.cancelled) }
        }
        defer {
            // The share held at exit: a retry's, after one.
            if budgeted > 0 { state.windows.release(budgeted) }
            // A large window or a large model goes back with the file.
            if window + model > StreamWorkers.keptWindow { slot.value.reader.releaseMemory() }
        }
        // RAR 1.5–4.x: the decoder makes no larger PPMd model than the one budgeted (the first block's). A block further
        // on asking for more (`limitExceeded`) has the file decoded again from its start with that model budgeted, below.
        let rar4 = data.rar4Version != nil
        if rar4 { slot.value.reader.limitPPMd(to: model) }
        try rethrowing(as: EntryError<RarError>.source) { () throws(RarError) in try slot.value.reader.start(index, continuing: false) }
        // What's been written: decoding again, the bytes up to here are decoded, checked against what was written (the
        // checksum so far), and dropped; the checksum, over what was written and what follows, checks the whole file.
        var written = 0
        var more = true
        while more {
            var count = 0
            do throws(RarError) {
                // Only what the last fill gave back (nothing, after one under the resident floor).
                if slot.value.givenBack > 0 {
                    buffer.reuse(slot.value.givenBack)
                    slot.value.givenBack = 0
                }
                count = try Self.fill(buffer, from: &slot.value.reader, more: &more)
            } catch where rar4 && error.isLimitExceeded && slot.value.reader.requestedPPMdMemory > model {
                // A model past its share: the share goes back, one with the model asked for is waited for (the
                // writers' budget holds only files decoded whole, which finish without waiting on it), and the file is
                // decoded again. A later block asking for more still comes back here, with a larger model each time: twice the
                // last (at most the largest), or what's asked for if more, so a file is decoded again a few times at most.
                if budgeted > 0 { state.windows.release(budgeted) }
                model = min(max(slot.value.reader.requestedPPMdMemory, model &* 2), DataReader.maximumPPMdModel)
                budgeted = base + model
                guard await state.windows.acquire(bytes: budgeted) else {
                    budgeted = 0
                    throw .source(.cancelled)
                }
                do throws(RarError) {
                    slot.value.reader.limitPPMd(to: model)
                    try slot.value.reader.start(index, continuing: false)
                    var fresh = archive.checksum(index)
                    defer { fresh.wipe() }
                    try Self.skip(written, in: buffer, from: &slot.value.reader, matching: checksum, fresh: fresh)
                } catch {
                    throw .source(error)
                }
                more = true
                continue
            } catch {
                throw .source(error)
            }
            guard count > 0 else { break }
            let bytes = buffer.bytes(0..<count)
            checksum.update(bytes)
            try await Self.write(bytes, to: &output)
            written += count
            buffer.giveBack(count)
            slot.value.givenBack = count
            if more, output.isSkipped { return false }
        }
        try await Self.finish(checksum, overrun: slot.value.reader.overrun, to: &output)
        return true
    }

    /// Fills `buffer` from `reader`: the bytes decoded (`more`: whether there are more).
    private static func fill(_ buffer: RawStorage, from reader: inout DataReader, more: inout Bool) throws(RarError) -> Int {
        // Unsafe: an output span over the writer's own buffer. Safe: only this writer uses its slot, one file at a time;
        // the bytes are written before the buffer is reused.
        try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { space throws(RarError) -> Int in
            while space.freeCapacity > 0 {
                more = try reader.read(into: &space)
                if !more { break }
            }
            return space.byteCount
        }
    }

    /// Decodes `count` bytes from `reader` through `buffer` and drops them (a file decoded again up to what was
    /// written), checking them against `written`, the checksum of the bytes written (`fresh` starts the same checksum).
    private static func skip(
        _ count: Int, in buffer: RawStorage, from reader: inout DataReader, matching written: DataChecksum, fresh: DataChecksum
    ) throws(RarError) {
        var checksum = fresh
        var left = count
        while left > 0 {
            var more = true
            // Unsafe: an output span over the writer's own buffer. Safe: as in `fill`; nothing else reads these bytes.
            let filled = try unsafe buffer.withOutputRawSpan(overwriting: 0..<min(left, buffer.byteCount)) { space throws(RarError) -> Int in
                while space.freeCapacity > 0 {
                    more = try reader.read(into: &space)
                    if !more { break }
                }
                return space.byteCount
            }
            checksum.update(buffer.bytes(0..<filled))
            left -= filled
            if left > 0, !more { break }
        }
        // Decoding the same data again gave other bytes, or fewer: not what was written (never, decoding being
        // deterministic).
        guard left == 0, checksum.matches(written) else { throw .decoding(.invalidValue, "") }
    }

    /// A file of a stream decoded by a stream worker: each chunk it overlaps, as it's decoded.
    private nonisolated(nonsending) func writeStreamed(
        _ index: Int, table: StreamTable, file: Int, to output: inout FileOutput
    ) async throws(EntryError<RarError>) -> Bool {
        var checksum = state.archive.checksum(index)
        defer { checksum.wipe() }
        let start = table.fileStarts[file], end = table.fileStarts[file + 1]
        var chunk = table.chunk(containing: start)
        var position = start
        // An empty file waits for the chunk where it starts: its data (none) is decoded by then, and any failure known.
        var first = true
        reading: while position < end || first {
            first = false
            switch await table.wait(for: chunk) {
            case let .failed(error):
                try Self.checkDeferred(table, file)
                throw .source(streamFailure(table, file) ?? error)
            case .passed:
                // Resolved without this file: it's empty, or its data ended before this chunk.
                try Self.checkDeferred(table, file)
                if let failure = streamFailure(table, file) { throw .source(failure) }
                if position < table.dataEnd(of: file) { throw .source(.cancelled) }
                break reading
            case let .buffer(buffer):
                // Deferred, or failed, before this chunk was published (the stream broke in it): none of it is written.
                try Self.checkDeferred(table, file)
                if let failure = streamFailure(table, file) { throw .source(failure) }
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
                // Skipped: the stream goes on only for the files that need it (this one's release says it's done with it:
                // `StreamTable.releaseAll(file:)`).
                if output.isSkipped { return false }
                position = to
                chunk += 1
            }
        }
        try Self.checkDeferred(table, file)
        if let failure = streamFailure(table, file) { throw .source(failure) }
        try await Self.finish(checksum, overrun: table.overrun(of: file), to: &output)
        return true
    }

    /// Throws Disk's `deferred` if file `file`'s stream was deferred at or before it (``StreamTable/deferStream(from:)``):
    /// Disk removes what was written of it and parks it for the second pass.
    @inline(__always)
    private static func checkDeferred(_ table: StreamTable, _ file: Int) throws(EntryError<RarError>) {
        if table.isDeferred(file) { throw .disk(.deferred) }
    }

    /// File `file`'s failure from its stream, or `nil`: the stream's own error for the file where it broke, and for a
    /// later one that it can't be decoded because of that file (`ArchiveStorage.failure(after:_:)`, as verification
    /// reports it).
    private func streamFailure(_ table: StreamTable, _ file: Int) -> RarError? {
        guard let (error, broken) = table.failure(of: file) else { return nil }
        return broken == file ? error : state.archive.failure(after: table.files[broken], error)
    }

    /// Checks a decoded file's checksum over its data and `overrun` (what the decoder wrote past its size), then writes
    /// the overrun after the data, as unrar does (``Overrun``): Disk takes it for a file planned without a size, and
    /// refuses it for a checksummed one, held to its header's size, which then fails rather than being written short.
    private nonisolated(nonsending) static func finish(
        _ checksum: DataChecksum, overrun: Overrun, to output: inout FileOutput
    ) async throws(EntryError<RarError>) {
        try rethrowing(as: EntryError<RarError>.source) { () throws(RarError) in try checksum.check(overrun: overrun) }
        guard overrun.count > 0 else { return }
        try await write(overrun.bytes.span.bytes, to: &output)
    }

    @inline(__always)
    private nonisolated(nonsending) static func write(_ bytes: RawSpan, to output: inout FileOutput) async throws(EntryError<RarError>) {
        try await rethrowingAsync(as: EntryError<RarError>.disk) { () async throws(DiskError) in try await output.write(bytes) }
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
    /// Whether a file's PPMd model is budgeted from its first block (``RarExtractionOptions/budgetsPeekedModel``).
    let budgetsPeekedModel: Bool
    /// The parts whose packed checksums didn't match, as the writers and the stream workers passed them: the
    /// extraction's warnings.
    let packedChecks: PackedChecksumLog

    init(archive: ArchiveStorage, writers: Int, options: RarExtractionOptions) {
        self.archive = archive
        probe = options.probe
        let packedChecks = PackedChecksumLog()
        self.packedChecks = packedChecks
        let maximumDictionarySize = options.maximumDictionarySize, probe = options.probe, readsWhole = options.readsWhole
        kits = WriterLocal(writers: writers) {
            WriterKit(reader: DataReader(
                archive: archive, maximumDictionarySize: maximumDictionarySize, probe: probe, packedChecks: packedChecks, readsWhole: readsWhole
            ))
        }
        beforeWrite = options.beforeWrite
        windows = AsyncByteBudget(capacity: options.decoderMemory)
        budgetsPeekedModel = options.budgetsPeekedModel
    }
}
