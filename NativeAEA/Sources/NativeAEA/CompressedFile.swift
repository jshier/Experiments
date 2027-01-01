import Bytes
import BytesAsync
public import BytesCompression
import BytesCompressionAsync
public import Disk

/// A single compressed file (`.gz`, `.bz2`, `.xz`, `.zst`, `.lzma`, `.Z`, `.lz4`, `.lzfse`, `.br`, `.lz`): one stream,
/// decoded in order by BytesCompression's streaming decoders (`StreamBlockSource`) and written as one file by Disk's
/// writers, in pieces as they're decoded (`Planner.beginStreamedFile`: the size is known only at the end), plain.
/// Archive Utility's single-file formats; what NativeArchives expands and `unwrap` extracts.
///
/// gzip members, Zstandard frames, xz streams, bzip2 streams, and lzip members that follow one another are one file, as
/// `gunzip`, `zstd -d`, `xz -d`, `bzip2 -d`, and `xz --format=lzip -d` decode them.
///
/// An `.xz` file's blocks (`xz -6 -T0`'s are 24 MiB, `xz -9 -T0`'s 192) and lzip members are decoded side by side and written where they belong as they come
/// (`UnorderedStreamSource`), on a file system that takes a file so; in order, each has to be held whole until those before it are written.
public final class CompressedFile: Sendable {
    public let path: FilePath
    /// The stream's format: from its first bytes, or by its name: `.br` (Brotli), or `.lzma`'s header (neither has a magic).
    public let format: DecompressionFormat
    /// The compressed file's size.
    public let size: Int
    /// The file, open for reading until ``close()``.
    private let file: InputFile
    /// Where the stream starts: after `.lzma`'s 13-byte header; 0 otherwise.
    private let streamStart: Int

    /// The decoded bytes per piece: ChunkedDecompressor's chunk, each a writer's job.
    static let pieceSize = 1 << 20

    /// Opens `path` and reads what its stream is.
    ///
    /// - Throws: ``AEAError/invalidHeader(_:)`` for a file that isn't one of the streaming formats (or a `.lzma` whose
    ///   header is invalid); Disk's errors opening or reading it.
    public convenience init(path: FilePath) throws(AEAError) {
        try self.init(file: AEAArchive.open(path), path: path)
    }

    /// ``init(path:)`` for a file the caller opened (a split one's parts, `InputFile(parts:)`), named `path`: its extension
    /// says what its bytes don't. The archive's to close from here on, also when this throws.
    public init(file: InputFile, path: FilePath) throws(AEAError) {
        // Closed by `close()`, or here if `init` throws.
        do throws(AEAError) {
            let head = try AEAArchive.read(file, at: 0, count: min(file.count, 16))
            let (format, start) = try Self.format(of: head, pathExtension: path.extension)
            self.format = format
            streamStart = start
        } catch {
            file.close()
            throw error
        }
        self.file = file
        self.path = path
        size = file.count
    }

    /// The formats that stream, by their first bytes; then by the file's extension, Brotli (`.br`, which has no magic)
    /// and LZMA (`.lzma`, and `.tlz` without lzip's magic: LZMA_Alone) by its 13-byte header: the properties byte, the
    /// dictionary size, and the decoded size (all ones: unknown, the stream ending with its marker).
    static func format(of head: [UInt8], pathExtension: String?) throws(AEAError) -> (DecompressionFormat, start: Int) {
        if let detected = DecompressionFormat(detecting: head.span.bytes) {
            switch detected {
            case .deflate(.gzip), .bzip2, .xz, .zstd, .lzw, .lz4Frame, .lzfse, .lz4(framed: true), .lzip: return (detected, 0)
            default: throw .invalidHeader("a compressed file in a format decoded only whole (LZBITMAP, LZRAVEN, raw LZ4)")
            }
        }
        let ext = pathExtension?.lowercased()
        // Brotli has no magic: a `.br` file is taken as one, and fails as damaged if it isn't.
        if ext == "br" { return (.brotli, 0) }
        // `.tlz` is lzip's tar (its magic, above) or lzma-utils' (LZMA_Alone, which has none).
        guard ext == "lzma" || ext == "tlz" else { throw .invalidHeader("not a compressed file") }
        let (properties, decodedSize) = try rethrowing(as: {
            $0 == .insufficientData ? AEAError.truncated : AEAError.invalidHeader("an .lzma file's properties")
        }) { () throws(BytesError) in
            try LZMAProperties.alone(head.span.bytes)
        }
        // A size past `Int`'s range is no real file's: unknown, as the stream's own end marker then says.
        let size = decodedSize.flatMap { Int(exactly: $0) }
        return (.lzma(properties, uncompressedSize: size), LZMAProperties.aloneHeaderSize)
    }

    /// Closes the file: the end of reading it. Safe to call more than once.
    public func close() {
        file.close()
    }

    /// The first `count` decoded bytes (fewer if the stream is shorter): what's inside, for telling a compressed tar or
    /// cpio archive from a single file. A streaming format decodes only what fills `count` bytes, through a read buffer of
    /// a unit's size (a `ChunkedDecompressor`, used before, made two 1.3 MB buffers and decoded a whole chunk of up to
    /// 1 MiB for 512 bytes); the others decode their first chunk.
    public func decodedPrefix(_ count: Int) throws(AEAError) -> [UInt8] {
        if format.isStreamable { return try streamedPrefix(count) }
        var decoder = ChunkedDecompressor()
        decoder.stageInput()
        var offset = streamStart
        var readFailure: DiskError?
        defer { decoder.releaseMemory() }
        let decoded: [UInt8]
        do throws(BytesError) {
            decoded = try prefix(count, &decoder, &offset, &readFailure)
        } catch {
            if let readFailure { throw AEAError(readFailure) }
            throw .streamDecompressionFailed(block: 0, error)
        }
        return decoded
    }

    /// ``decodedPrefix(_:)`` for a streaming format: `Decompressor`'s streaming decode into the prefix, input read a
    /// unit at a time (the unconsumed rest moved to the front before each read).
    private func streamedPrefix(_ count: Int) throws(AEAError) -> [UInt8] {
        var prefix = [UInt8](repeating: 0, count: count)
        guard count > 0 else { return [] }
        var decoder = try rethrowing(as: { AEAError.streamDecompressionFailed(block: 0, $0) }) { () throws(BytesError) in
            try Decompressor(for: format)
        }
        defer { decoder.releaseMemory() }
        var input = [UInt8](repeating: 0, count: max(format.maximumUnitByteCount ?? 0, 64 << 10))
        var held = 0, offset = streamStart, produced = 0
        var atEnd = false
        while produced < count {
            if !atEnd, held < input.count {
                let take = min(input.count - held, size - offset)
                if take > 0 {
                    var bytes = input.mutableBytes
                    var target = bytes._mutatingExtracting(held..<(held + take))
                    try rethrowing(as: { AEAError($0) }) { () throws(DiskError) in
                        try target.withUnsafeMutableBytes { buffer throws(DiskError) in
                            // Unsafe: the read buffer's free part, valid inside the closure.
                            try unsafe file.read(at: offset, into: buffer)
                        }
                    }
                    held += take
                    offset += take
                }
                atEnd = offset >= size
            }
            let progress = try rethrowing(as: { AEAError.streamDecompressionFailed(block: 0, $0) }) { () throws(BytesError) in
                var room = prefix.mutableSpan
                return try room.withOutputRawSpan(overwritingFrom: produced) { out throws(BytesError) -> TransformProgress in
                    try decoder.decompress(input.span.bytes.extracting(0..<held), into: &out)
                }
            }
            produced += progress.produced
            // The unconsumed input to the front.
            if progress.consumed > 0 {
                input.withUnsafeMutableBytes { buffer in
                    // Unsafe: a move within the buffer, `held - consumed` bytes from `consumed`.
                    unsafe buffer.baseAddress!.copyMemory(from: buffer.baseAddress! + progress.consumed, byteCount: held - progress.consumed)
                }
                held -= progress.consumed
            }
            switch progress.status {
            case .finished:
                // A concatenating format's end is tentative while input remains (`.Z` reports one wherever its input
                // runs out): the decoder goes on with more.
                if format.endIsFinal(unconsumed: held, inputEnded: atEnd) {
                    // Shortened in place (a copy would be another allocation).
                    prefix.removeLast(count - produced)
                    return prefix
                }
            case .needsInput:
                // Input ended inside the stream: cut short, as the chunked decoding reports it.
                if atEnd, progress.consumed == 0, progress.produced == 0 {
                    throw .streamDecompressionFailed(block: 0, .insufficientData)
                }
            case .needsOutput:
                break
            }
        }
        return prefix
    }

    /// ``decodedPrefix(_:)``'s chunked decoding: a read that fails sets `readFailure` and ends the input.
    private func prefix(_ count: Int, _ decoder: inout ChunkedDecompressor, _ offset: inout Int, _ readFailure: inout DiskError?) throws(BytesError) -> [UInt8] {
        try decoder.start(format, decodedSize: nil)
        var prefix: [UInt8] = []
        while prefix.count < count {
            switch try unsafe decoder.nextChunk(into: 0) {
            case let .chunk(bytes, finished):
                // Unsafe: the chunk's bytes, valid until the next call into buffer 0 (the next turn of this loop).
                // Safe: copied here, before that.
                unsafe prefix.append(contentsOf: bytes.prefix(count - prefix.count))
                if finished { return prefix }
            case .needsInput:
                let file = file, end = size
                var position = offset, failure: DiskError?
                _ = try decoder.fillInput { room in
                    let take = min(room.byteCount, end - position, 256 << 10)
                    guard take > 0 else { return 0 }
                    do throws(DiskError) {
                        // Unsafe: the room's first `take` bytes to `InputFile`'s raw read. Safe: `take` is at most
                        // the room's count, and the buffer is valid inside `withUnsafeMutableBytes`, which the read
                        // returns within.
                        try room.withUnsafeMutableBytes { buffer throws(DiskError) in
                            try unsafe file.read(at: position, into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<take]))
                        }
                    } catch {
                        failure = error
                        return 0
                    }
                    position += take
                    return take
                }
                offset = position
                if let failure {
                    readFailure = failure
                    throw .insufficientData
                }
            }
        }
        return prefix
    }

    /// The decoded stream as a source of blocks (not yet running).
    func source(_ options: AEAReadOptions, heldBeyondDecoding held: Int) -> any StreamingBlockSource<AEAError> {
        // The consumer holds the block it's waiting with and the one before it (the last piece is known only when the
        // stream ends). Independent units (xz blocks, bzip2 blocks, Zstandard frames) decode in parallel; one stream in
        // order.
        let decoders = options.decoders(for: format, into: held > 0 ? .oneFile : .memory)
        return ParallelStreamSource.make(
            stage: ArchiveFileStage(file: file, for: format, count: size - streamStart, decoders: decoders), format: format, file: streamStart..<size, blockSize: Self.pieceSize,
            decoders: decoders, chosenFor: options.chosenResources,
            extraBuffers: options.resolvedExtraBuffers(held: held, decoders: decoders), heldBuffers: held, consumerBuffers: 2,
            budget: options.resolvedBufferBudget(held: held)
        )
    }

    /// Decodes the file into `name` in `destination`, a directory the caller opened (with the options' policies on a
    /// duplicate of its descriptor, as the archives' `extract(into:options:)` do).
    ///
    /// The progress (`options.disk.progress`) counts one entry and its bytes against an estimate: the bytes decoded
    /// so far scaled by the share of the compressed file read, exact once the stream ends.
    ///
    /// What's at `name` already, and to be replaced (``AEAExtractionOptions/existingItems``), goes once the first of the new file is written: a stream damaged in its first
    /// megabytes leaves it, one damaged later doesn't. (So there the stream is always decoded in order: the first piece written would otherwise be whichever is done first.)
    ///
    /// - Parameter name: The file's name (one component: what the caller names the decoded file, usually the
    ///   compressed file's less its extension).
    @concurrent @discardableResult
    public func extract(into destination: Destination, name: String, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let target = try Extractor.reopen(destination, options: options)
        let started = MonotonicClock.now
        /// What a try that failed has added to the progress.
        var discarded = 0
        if let pieces = pieces(into: target, name: name, options: options) {
            if let statistics = try await extracted(pieces, into: target, name: name, options: options, since: started) { return statistics }
            discarded = pieces.bytesTaken
        }
        let source = source(options.read, heldBeyondDecoding: options.heldBuffers)
        let outcome: Result<AEAStatistics, AEAError> = await source.withDecoding { _ in
            do throws(AEAError) {
                return try await .success(Self.extract(source, into: target, name: name, inputSize: size - streamStart, after: discarded, options: options))
            } catch {
                return .failure(error)
            }
        }
        // The extraction's own descriptor: its last use was Disk's last pass.
        target.close()
        var statistics = try outcome.get()
        statistics.seconds = MonotonicClock.seconds(since: started)
        statistics.unreleasedBuffers = source.pool.buffersInUse
        return statistics
    }

    /// The decoded stream in pieces that come in no order, each written where it belongs. `nil` where it has no units that decode apart, where the destination needs its bytes in
    /// order, where that's the faster way, and where something is at `name` already (``extract(into:name:options:)`` says why).
    private func pieces(into destination: Destination, name: String, options: AEAExtractionOptions) -> UnorderedStreamSource<ArchiveFileStage>? {
        switch format {
        case .xz, .lzip: break
        default: return nil
        }
        let decoders = options.read.decoders(for: format, into: .oneFile)
        guard decoders >= 2, destination.leavesGaps, Self.isVacant(name, in: destination),
              let source = UnorderedStreamSource.make(
                  stage: ArchiveFileStage(file: file), format: format, file: streamStart..<size, decoders: decoders, budget: options.read.resolvedBufferBudget(held: 1),
                  blockSize: Self.pieceSize, evenIfSlower: options.prefersPieces
              )
        else { return nil }
        // (Smaller files Disk gathers first, and writes at once.)
        return source.size > options.disk.stagingCapacity ? source : nil
    }

    /// Whether nothing is at `name`. (A name that can't be looked up can't be written either, which decoding in order reports.)
    private static func isVacant(_ name: String, in destination: Destination) -> Bool {
        let bytes = Array(name.utf8)
        do throws(DiskError) {
            return try destination.existingItem(at: EntryPath(validating: bytes.span.bytes)) == nil
        } catch {
            return false
        }
    }

    /// The file extracted from `pieces`, and `target` closed; or `nil`, and `target` open, where it has to be decoded in order after all.
    ///
    /// (A function of its own: what it keeps across its waits would make the frame larger that every format's extraction starts with.)
    @inline(never)
    private nonisolated(nonsending) func extracted(
        _ pieces: UnorderedStreamSource<ArchiveFileStage>, into target: Destination, name: String, options: AEAExtractionOptions, since started: Int
    ) async throws(AEAError) -> AEAStatistics? {
        do throws(AEAError) {
            var statistics = try await Self.extract(pieces, into: target, name: name, options: options)
            target.close()
            statistics.seconds = MonotonicClock.seconds(since: started)
            return statistics
        } catch {
            // Members found from the file's end aren't members for certain: what trails the last can look like the end of one. Decoding in order says what they are.
            if format == .lzip, case .streamDecompressionFailed = error { return nil }
            target.close()
            throw error
        }
    }

    /// Whether ``extract(into:name:options:)`` writes the file into `destination` in no order (tests: that what they check is that).
    package func isWrittenInPieces(into destination: Destination, name: String, options: AEAExtractionOptions) -> Bool {
        pieces(into: destination, name: name, options: options) != nil
    }

    /// Disk's extraction of the one file from pieces in no order: one writer takes them as they come.
    private nonisolated(nonsending) static func extract(
        _ source: UnorderedStreamSource<ArchiveFileStage>, into destination: Destination, name: String, options: AEAExtractionOptions
    ) async throws(AEAError) -> AEAStatistics {
        options.disk.progress?.setExpected(entries: 1, bytes: source.size)
        var settings = options.disk.scheduled(for: nil, maximumWriters: 1)
        settings.writers = 1
        let nameBytes = Array(name.utf8)
        let outcome: Result<ExtractionReport<AEAError>, ExtractionError<AEAError, AEAError>> = await source.withDecoding {
            do throws(ExtractionError<AEAError, AEAError>) {
                return try await .success(Extraction.run(into: destination, source: PieceContents(source: source), settings: settings) { planner async throws(AEAError) in
                    _ = try await onDisk { () async throws(DiskError) in
                        try await planner.file(EntryPath(validating: nameBytes.span.bytes), size: source.size, contents: PieceContents.WholeFile())
                    }
                })
            } catch {
                return .failure(error)
            }
        }
        let report: ExtractionReport<AEAError>
        do throws(ExtractionError<AEAError, AEAError>) {
            report = try outcome.get()
        } catch {
            switch error {
            case let .disk(error): throw AEAError(error)
            case let .plan(error), let .source(error): throw error
            }
        }
        var statistics = AEAStatistics()
        statistics.entries = 1
        statistics.files = 1
        statistics.fileBytes = source.size
        statistics.duplicatesDropped = report.duplicatesDropped
        statistics.topLevelNames = report.topLevelNames
        for failure in report.failures {
            switch failure.error {
            case let .disk(error): statistics.failures.append(EntryFailure(path: failure.path, tag: failure.tag, error: .disk(error)))
            // The stream's own failure is the extraction's, as it is where it's decoded in order.
            case let .source(error): throw error
            }
        }
        // Not written to its end, and nothing more comes.
        if !statistics.failures.isEmpty, let progress = options.disk.progress { progress.setExpected(entries: 1, bytes: progress.bytes) }
        statistics.shortfalls = report.shortfalls
        statistics.phaseSeconds = report.phaseSeconds
        statistics.writerWork = report.writerSeconds
        statistics.writeSeconds = report.writerSeconds.values.reduce(0, +)
        statistics.decodeSeconds = Double(source.counters.busy.load(ordering: .relaxed)) / 1e9
        statistics.readSeconds = Double(source.counters.read.load(ordering: .relaxed)) / 1e9
        statistics.walkWaitForSegments = Double(source.counters.wait.load(ordering: .relaxed)) / 1e9
        statistics.peakSegmentBuffers = source.peakBuffersInUse
        statistics.unreleasedBuffers = source.buffersInUse
        return statistics
    }

    /// Disk's extraction of the one file, the decoded blocks its pieces: each is queued when the next arrives, so the
    /// last is known to be last.
    private nonisolated(nonsending) static func extract(
        _ source: any StreamingBlockSource<AEAError>, into destination: Destination, name: String, inputSize: Int, after discarded: Int, options: AEAExtractionOptions
    ) async throws(AEAError) -> AEAStatistics {
        let pool = source.pool
        let progress = options.disk.progress
        progress?.setExpected(entries: 1, bytes: discarded + inputSize)
        var settings = options.scheduling(for: pool)
        // One file written plain: a writer hands its piece to a file system lane and waits, and the pieces go in order, so a second
        // writer would only wait for its turn. (Up to a writer a lane started, one whenever none waited as a piece came: how many
        // followed the disk's stalls, 3 mallocs each and the queues they waited in.)
        settings.writers = 1
        let nameBytes = Array(name.utf8)
        var decoded = 0
        let report: ExtractionReport<Never>
        do throws(ExtractionError<AEAError, Never>) {
            report = try await Extraction.run(into: destination, source: SegmentContents(pool: pool), settings: settings) {
                (planner: inout Planner<SegmentContents>) async throws(AEAError) in
                var pending: DecodedBlock?
                var file: LargeFileToken?
                while let block = try await source.nextBlock() {
                    if let previous = pending.take() {
                        if file == nil {
                            file = try await onDisk { () async throws(DiskError) in
                                try await planner.beginStreamedFile(EntryPath(validating: nameBytes.span.bytes))
                            }
                        }
                        // The job's reference: the writer releases it once the piece is written.
                        pool.retain(previous.buffer.index)
                        let contents = SegmentContents.Contents(buffer: previous.buffer.index, offset: 0, count: previous.rawSize)
                        try await onDisk { () async throws(DiskError) in
                            try await planner.piece(contents, of: file!, at: previous.rawOffset, count: previous.rawSize)
                        }
                    }
                    decoded = block.rawOffset + block.rawSize
                    pending = consume block
                    // An estimate until the end: the bytes so far, scaled by the share of the input read.
                    let consumed = source.consumedInput.load(ordering: .relaxed)
                    if consumed > 0 { progress?.setExpected(entries: 1, bytes: discarded + max(decoded, Int(Double(decoded) * Double(inputSize) / Double(consumed)))) }
                }
                progress?.setExpected(entries: 1, bytes: discarded + decoded)
                guard let last = pending.take() else {
                    // Nothing decoded: an empty file.
                    _ = try await onDisk { () async throws(DiskError) in
                        try await planner.file(EntryPath(validating: nameBytes.span.bytes), size: 0, contents: SegmentContents.Contents())
                    }
                    return
                }
                pool.retain(last.buffer.index)
                let contents = SegmentContents.Contents(buffer: last.buffer.index, offset: 0, count: last.rawSize)
                try await onDisk { () async throws(DiskError) in
                    if let file {
                        try await planner.piece(contents, of: file, at: last.rawOffset, count: last.rawSize, isLast: true)
                    } else {
                        // The whole file in one block: one job.
                        _ = try await planner.file(EntryPath(validating: nameBytes.span.bytes), size: last.rawSize, contents: contents)
                    }
                }
                // Every block taken: the decoder has ended.
                source.stop(nil)
            }
        } catch {
            switch error {
            case let .disk(error): throw AEAError(error)
            case let .plan(error): throw error
            // The blocks' source can't fail (blocks are decoded before they're planned).
            case let .source(impossible): switch impossible {}
            }
        }
        var statistics = AEAStatistics()
        statistics.entries = 1
        statistics.files = 1
        statistics.fileBytes = decoded
        statistics.duplicatesDropped = report.duplicatesDropped
        statistics.topLevelNames = report.topLevelNames
        statistics.failures = report.failures
        statistics.shortfalls = report.shortfalls
        statistics.phaseSeconds = report.phaseSeconds
        statistics.writerWork = report.writerSeconds
        statistics.writeSeconds = report.writerSeconds.values.reduce(0, +)
        statistics.decodeSeconds = Double(source.counters.busy.load(ordering: .relaxed)) / 1e9
        statistics.readSeconds = Double(source.counters.read.load(ordering: .relaxed)) / 1e9
        statistics.walkWaitForSegments = Double(source.counters.wait.load(ordering: .relaxed)) / 1e9
        statistics.peakSegmentBuffers = pool.peakInUse.load(ordering: .relaxed)
        return statistics
    }

    /// `body`'s Disk error as NativeAEA's.
    private nonisolated(nonsending) static func onDisk<R>(_ body: () async throws(DiskError) -> R) async throws(AEAError) -> R {
        try await rethrowingAsync(as: { AEAError($0) }, body)
    }

    /// Decodes the whole stream, writing nothing: whether it's intact (each format's own checks: gzip's CRC-32 and
    /// size, Zstandard's and xz's checksums, bzip2's CRCs).
    ///
    /// - Returns: The decoded size.
    @concurrent
    public func verify(options: AEAReadOptions = .init()) async throws(AEAError) -> Int {
        let source = source(options, heldBeyondDecoding: 0)
        let outcome: Result<Int, AEAError> = await source.withDecoding { _ in
            do throws(AEAError) {
                var decoded = 0
                while let block = try await source.nextBlock() {
                    decoded = block.rawOffset + block.rawSize
                }
                return .success(decoded)
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }
}

/// A file's contents as ``UnorderedStreamSource`` decodes them: each piece written where it belongs, as it comes.
private struct PieceContents: ContentSource {
    typealias Failure = AEAError

    /// There's one file, and it's all of the stream.
    struct WholeFile: Sendable {}

    let source: UnorderedStreamSource<ArchiveFileStage>

    func write(_ contents: WholeFile, to output: inout FileOutput) async throws(EntryError<AEAError>) {
        // Asked of the destination before the source was chosen, for a plain file without a resource fork.
        guard output.takesAnyOrder() else { throw .disk(.invalidMetadata("a file whose bytes come in no order, where they have to be in order")) }
        while true {
            let next: StreamPiece?
            do throws(AEAError) { next = try await source.nextPiece() } catch { throw .source(error) }
            guard let piece = next else { return }
            defer { source.release(piece) }
            do throws(DiskError) {
                try await output.write(source.bytes(of: piece), at: piece.offset)
            } catch {
                throw .disk(error)
            }
        }
    }

    /// The writer is done with the file, or never began it: nobody takes what's still decoded.
    func release(_ contents: WholeFile) { source.stop() }
}
