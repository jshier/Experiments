internal import Bytes
internal import BytesAsync
internal import BytesCrypto
import Disk

/// One archive's part of an extraction, shared by its jobs: what a writer needs to decode an entry.
final class ArchiveJob: Sendable {
    let archive: ZipArchive
    /// The entries being extracted (the caller's selection): jobs name them by index.
    let entries: [ZipEntry]
    /// The password's UTF-8, made once for the extraction and cleared when it's over.
    let password: SecretBytes?
    /// Where the archive's entries go in the destination, with a trailing `/` (empty: the destination itself).
    let prefix: String
    /// ``ZipExtractionOptions/beforeWrite``.
    let beforeWrite: (@Sendable (Int) async -> Void)?
    /// ``ZipExtractionOptions/onSplit``.
    let onSplit: (@Sendable (UInt64) -> Void)?
    /// Every entry of the archive is selected: its writers read all of the file between them.
    let readsWhole: Bool
    /// ``ZipExtractionOptions/resources`` and ``ZipExtractionOptions/decoders``.
    let resources: SystemResources
    let decoders: Int?
    /// What the models of the PPMd entries decoded at once may take, all of the extraction's archives together; `nil` without such entries.
    let modelBudget: AsyncByteBudget?

    init(
        archive: ZipArchive, entries: [ZipEntry], password: String?, prefix: String, resources: SystemResources, decoders: Int?, modelBudget: AsyncByteBudget? = nil,
        beforeWrite: (@Sendable (Int) async -> Void)? = nil, onSplit: (@Sendable (UInt64) -> Void)? = nil
    ) {
        self.archive = archive
        self.entries = entries
        self.password = password.map(SecretBytes.init(utf8Of:))
        self.prefix = prefix
        self.beforeWrite = beforeWrite
        self.onSplit = onSplit
        self.resources = resources
        self.decoders = decoders
        self.modelBudget = modelBudget
        readsWhole = entries.count >= archive.entries.count
    }
}

/// Where Disk's writers get entries' bytes: each job names an entry, which the writer decodes (in its own decoder,
/// outside the file system limit) and hands to its `FileOutput`.
///
/// - Unencrypted stored entries are written from the mapped archive: whole, or in 8 MiB pieces when larger, each
///   checksummed just before it's written (the 1 GB stored entry: 250 ms checksummed whole then written whole, 180 ms
///   in pieces; RESULTS.md, step15).
/// - Others are decoded a chunk (up to 1 MB) at a time into the writer's decoder and each chunk written before the next
///   is decoded; from 4 MB, decoding runs in a child task while the writer writes the previous chunk (two buffers
///   alternate).
/// - A large one that has more of the machine to itself than others need is decoded by several child tasks (``DecodingShares``, ``ZipArchive/laneSource(for:_:in:lanes:on:into:readsWhole:)``).
/// - The size and CRC-32 are checked after the file's last bytes are written: Disk finishes a file only once `write`
///   returns, so a damaged entry's file is removed when this throws.
///
/// Failures are thrown as they are: the archive's as `EntryError.source` (a ``ZipError``), the output's as
/// `EntryError.disk`; ``ZipExtractionFailure/error`` and the extraction's throw carry both as ``ZipError``.
struct ZipContentSource: ContentSource {
    typealias Failure = ZipError

    struct Contents: Sendable {
        let job: ArchiveJob
        /// The entry's index in `job.entries`.
        let entry: Int32
    }

    /// Compressed entries at least this big decode in a child task while the writer writes (several chunks' worth).
    static var overlapThreshold: UInt64 { 4 << 20 }
    /// Unencrypted stored entries bigger than this are written in pieces of this size, each checksummed first.
    static var storedPieceSize: Int { 8 << 20 }

    /// A decoder per writer, made on its first compressed or encrypted entry.
    let decoders: WriterLocal<ZipDecoder>
    /// What's left to decode of every archive added.
    let shares = DecodingShares()

    init(writers: Int) {
        decoders = WriterLocal(writers: writers) { ZipDecoder() }
    }

    func write(_ contents: Contents, to output: inout FileOutput) async throws(EntryError<ZipError>) {
        let job = contents.job
        let entry = job.entries[Int(contents.entry)]
        if let beforeWrite = job.beforeWrite { await beforeWrite(Int(contents.entry)) }
        try await Self.write(entry, of: job, to: &output, decoders: decoders, shares: shares)
    }

    /// Nothing to give back: a job holds its archive, released with it. (Entries that are one item are Disk's to
    /// order: a later one waits for or supersedes the earlier.)
    func release(_ contents: Contents) {}

    // MARK: Writing an entry

    private nonisolated(nonsending) static func write(
        _ entry: ZipEntry, of job: ArchiveJob, to output: inout FileOutput, decoders: WriterLocal<ZipDecoder>, shares: DecodingShares
    ) async throws(EntryError<ZipError>) {
        let archive = job.archive
        // The writer's own decoder (`WriterLocal`: no other writer touches its slot).
        let decoder = decoders.slot(for: output)
        // (Before anything can fail: what isn't decoded is taken off too.)
        let work = entry.decodingWork
        var part: DecodingShares.Part?
        if work >= DecodingShares.leastByteCount {
            part = shares.begin(work, on: job.resources, atMost: job.decoders)
        } else {
            shares.begin(work, batched: &decoder.value.begunWork)
        }
        // The entry's payload: in the archive's mapping, or one of a split archive's.
        let payload: Range<Int>
        var file: MappedFile?
        var cut: CutPayload?
        if let volumes = archive.volumes {
            let place = try rethrowing(as: { EntryError<ZipError>.source($0) }) { () throws(ZipError) in try archive.locatePayload(of: entry) }
            if place.isCut { cut = CutPayload(volumes.parts, place.range) } else { file = place.file }
            payload = place.range
        } else {
            payload = try rethrowing(as: { EntryError<ZipError>.source($0) }) { () throws(ZipError) in
                try archive.payloadRange(of: entry)
            }
        }
        guard let size = Int(exactly: entry.uncompressedSize) else {
            throw .source(.invalidRecord(.invalidValue, "size of '\(entry.path)'"))
        }
        if entry.method == ZipArchive.Method.stored, !entry.isEncrypted {
            if let cut { return try await writeStored(entry, cut: cut, size: size, readsWhole: job.readsWhole, to: &output) }
            try await writeStored(entry, payload: payload, in: file ?? archive.file, size: size, readsWhole: job.readsWhole, to: &output)
            return
        }
        if let lanes = part?.lanes, lanes > 1, cut == nil, let source = ZipArchive.laneSource(
            for: entry, payload, in: file ?? archive.file, lanes: lanes, on: job.resources, into: .oneFile, readsWhole: job.readsWhole
        ) {
            job.onSplit?(entry.uncompressedSize)
            var part = part.take()!
            return try await ZipArchive.read(entry, from: source, &part, failure: { .source($0) }) { bytes throws(EntryError<ZipError>) in
                try await writeBytes(bytes, to: &output)
            }
        }
        decoder.value.readsWhole = job.readsWhole
        if entry.isEncrypted { decoder.value.keptPassword = job.password }
        try rethrowing(as: { EntryError<ZipError>.source($0) }) { () throws(ZipError) in
            if let cut {
                try decoder.value.beginEntry(cut, entry: entry, password: nil)
            } else {
                // The mapping outlives the entry: `job.archive` keeps it for the extraction (the job outlives the write: the
                // queue holds it until `release`).
                try decoder.value.beginEntry(of: file ?? archive.file, payload, entry: entry, password: nil)
            }
        }
        defer { decoder.value.endEntry() }
        // (Its model is made, but the system gives it memory only as it's used.)
        let modelMemory = decoder.value.modelMemory
        if modelMemory > 0, let budget = job.modelBudget, await !budget.acquire(bytes: modelMemory) { throw .source(.cancelled) }
        defer {
            if modelMemory > 0 {
                decoder.value.releaseModel()
                job.modelBudget?.release(modelMemory)
            }
        }
        // (Waiting for memory doesn't end when the task is cancelled.)
        if modelMemory > 0, Task.isCancelled { throw .source(.cancelled) }
        if entry.method != ZipArchive.Method.stored, entry.uncompressedSize >= overlapThreshold {
            try await writeOverlapped(entry, decoder: decoder, size: size, &part, to: &output)
        } else {
            try await writeInline(entry, decoder: decoder, size: size, &part, to: &output)
        }
    }

    /// An unencrypted stored entry, from the mapped archive.
    private nonisolated(nonsending) static func writeStored(
        _ entry: ZipEntry, payload: Range<Int>, in file: MappedFile, size: Int, readsWhole: Bool, to output: inout FileOutput
    ) async throws(EntryError<ZipError>) {
        guard payload.count == size else {
            throw .source(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: UInt64(payload.count)))
        }
        // Unsafe: the payload's bytes as a span of their own. Safe: the mapping is the extraction's (`write`'s comment).
        let bytes = unsafe RawSpan(_unsafeBytes: file.buffer(payload))
        let whole = readsWhole ? 0..<file.count : payload
        var next = payload.lowerBound
        // Whole, or in pieces each checksummed just before it's written; a failed check removes the file.
        var crc: UInt = 0
        var offset = 0
        while offset < size {
            if payload.lowerBound + offset >= next { next = file.readAhead(at: payload.lowerBound + offset, within: whole) }
            let piece = bytes.extracting(offset..<min(offset + storedPieceSize, size))
            crc = ZipDecoder.crc32(crc, piece)
            try await writeBytes(piece, to: &output)
            offset += piece.byteCount
        }
        try check(entry, written: size, crc: crc)
    }

    /// An unencrypted stored entry that parts of a split archive cut: each part's bytes, in pieces.
    private nonisolated(nonsending) static func writeStored(
        _ entry: ZipEntry, cut: CutPayload, size: Int, readsWhole: Bool, to output: inout FileOutput
    ) async throws(EntryError<ZipError>) {
        guard cut.range.count == size else {
            throw .source(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: UInt64(cut.range.count)))
        }
        var crc: UInt = 0
        var position = cut.range.lowerBound
        var readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        while position < cut.range.upperBound {
            readAhead.advance(cut.parts, from: position, to: cut.range.upperBound)
            let run = cut.parts.run(at: position..<min(position + storedPieceSize, cut.range.upperBound))
            // Unsafe: the part's mapped bytes. Safe: `run` keeps the mapping past this write.
            let piece = unsafe RawSpan(_unsafeBytes: run.file.buffer(run.range))
            crc = ZipDecoder.crc32(crc, piece)
            try await writeBytes(piece, to: &output)
            position += run.range.count
        }
        try check(entry, written: size, crc: crc)
    }

    /// Writes `bytes` to the file: Disk's errors as `EntryError.disk`.
    @inline(__always)
    private nonisolated(nonsending) static func writeBytes(_ bytes: RawSpan, to output: inout FileOutput) async throws(EntryError<ZipError>) {
        try await rethrowingAsync(as: { EntryError<ZipError>.disk($0) }) { () async throws(DiskError) in
            try await output.write(bytes)
        }
    }

    /// ``ZipArchive/check(_:written:crc:)``: its errors as the source's.
    @inline(__always)
    private static func check(_ entry: ZipEntry, written: Int, crc: UInt) throws(EntryError<ZipError>) {
        try rethrowing(as: { EntryError<ZipError>.source($0) }) { () throws(ZipError) in
            try ZipArchive.check(entry, written: UInt64(written), crc: crc)
        }
    }

    /// Decodes a chunk, writes it, then decodes the next, on the writer's task.
    private nonisolated(nonsending) static func writeInline(
        _ entry: ZipEntry, decoder: WriterLocal<ZipDecoder>.Slot, size: Int, _ part: inout DecodingShares.Part?, to output: inout FileOutput
    ) async throws(EntryError<ZipError>) {
        // Unsafe (the chunks below): chunks point into the writer's decoder's buffers, which nothing else writes until
        // the next `nextChunk` into the same buffer.
        var crc: UInt = 0
        var written = 0
        while true {
            let next = try unsafe rethrowing(as: { EntryError<ZipError>.source($0) }) { () throws(ZipError) in
                try unsafe decoder.value.nextChunk(into: 0)
            }
            let count = unsafe next.chunk.bytes.count
            if count > 0 {
                written += count
                part?.add(count)
                // More than the entry's size: its own error, before Disk's.
                if written > size { try check(entry, written: written, crc: crc) }
                crc = unsafe ZipDecoder.crc32(crc, RawSpan(_unsafeBytes: next.chunk.bytes))
                try await writeBytes(unsafe RawSpan(_unsafeBytes: next.chunk.bytes), to: &output)
            }
            if unsafe next.finished { break }
        }
        // After the last write: a failed check removes the file (Disk finishes it after this returns).
        try check(entry, written: written, crc: crc)
    }

    /// Decodes in a child task while the writer writes the previous chunk: two buffers alternate (see
    /// ``ZipDecoder/nextChunk(into:)``), handed over by a ``ChunkHandoff``.
    ///
    /// The writer's decoder is lent to the child task, which alone uses it while the writer waits for its chunks (the
    /// group ends before `write` ends the entry).
    private nonisolated(nonsending) static func writeOverlapped(
        _ entry: ZipEntry, decoder: WriterLocal<ZipDecoder>.Slot, size: Int, _ part: inout DecodingShares.Part?, to output: inout FileOutput
    ) async throws(EntryError<ZipError>) {
        // Unsafe (here and at `close` and `fail` below): a handoff of `Chunk`s, which are pointers into the decoder's
        // buffers. Safe: these calls move no chunk; `send` and `receive` say why theirs stay valid.
        let handoff = unsafe ChunkHandoff()
        var crc: UInt = 0
        var written = 0
        // The child returns its error, as a value (a child that threw would type it `any Error`). The throwing group,
        // though nothing throws (`try?`: its `any Error` is never made): the non-throwing `withTaskGroup` measured one
        // more malloc per large entry (`Extract 32 MB text: Bytes`, 105 → 106).
        let failure = try? await withThrowingTaskGroup(of: ZipError?.self) { group -> EntryError<ZipError>? in
            group.addTask {
                defer { unsafe handoff.close() }
                var target = 0
                while true {
                    // Large entries only: stop promptly when the task is cancelled.
                    if Task.isCancelled { return .cancelled }
                    let next: (chunk: ZipDecoder.Chunk, finished: Bool)
                    do throws(ZipError) {
                        try unsafe next = decoder.value.nextChunk(into: target)
                    } catch {
                        return error
                    }
                    if unsafe !next.chunk.bytes.isEmpty {
                        // Returns once the writer has finished the previous chunk and taken this one: the other
                        // buffer is free. `false`: the writer failed; stop.
                        guard await unsafe handoff.send(next.chunk) else { return nil }
                        target ^= 1
                    }
                    if unsafe next.finished { return nil }
                }
            }
            do throws(EntryError<ZipError>) {
                // Unsafe: each chunk is in a decoder buffer the child doesn't write until the next `receive`.
                while let chunk = await unsafe handoff.receive() {
                    let bytes = unsafe RawSpan(_unsafeBytes: chunk.bytes)
                    written += bytes.byteCount
                    part?.add(bytes.byteCount)
                    guard written <= size else {
                        throw .source(.sizeMismatch(entry.path, expected: entry.uncompressedSize, actual: UInt64(written)))
                    }
                    crc = ZipDecoder.crc32(crc, bytes)
                    try await writeBytes(bytes, to: &output)
                }
            } catch {
                unsafe handoff.fail()
                group.cancelAll()
                return error
            }
            // The handoff closed: the child is done, with its error if it failed.
            for try await result in group {
                if let result { return .source(result) }
            }
            return nil
        }
        if let failure { throw failure }
        // After the last write: a failed check removes the file.
        try check(entry, written: written, crc: crc)
    }
}
