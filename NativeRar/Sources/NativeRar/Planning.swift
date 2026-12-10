internal import Bytes
internal import BytesAsync
internal import Darwin
internal import Disk
internal import System

/// Plans an archive's entries into Disk's planner (on the calling task), while the stream workers decode.
///
/// Works from the catalog's records: an entry's ``RarEntry`` is made only for an event, a failure, or a skip.
struct RarExtractor: ~Copyable {
    private var planner: Planner<RarContentSource>
    private let archive: ArchiveStorage
    private let catalog: Catalog
    private let layout: ExtractionLayout
    private let options: RarExtractionOptions
    private let observer: RarExtractionObserver
    private let record: PlanRecord
    private let umask: UInt16
    /// The entry's path in the destination, built here.
    private var path = [UInt8](repeating: 0, count: Int(PATH_MAX) * 2)

    private init(
        planner: consuming Planner<RarContentSource>, archive: ArchiveStorage, layout: ExtractionLayout, options: RarExtractionOptions,
        observer: RarExtractionObserver, record: PlanRecord
    ) {
        self.planner = planner
        self.archive = archive
        catalog = archive.catalog
        self.layout = layout
        self.options = options
        self.observer = observer
        self.record = record
        umask = UInt16(truncatingIfNeeded: getumask())
    }

    private consuming func finish() -> Planner<RarContentSource> {
        planner
    }

    @concurrent
    static func extract(
        _ archive: ArchiveStorage, into target: Destination, options: RarExtractionOptions, observer: RarExtractionObserver
    ) async throws(RarError) -> RarSummary {
        let layout = ExtractionLayout(archive, options: options)
        let writers = max(1, options.maxConcurrency ?? DiskDefaults.writers)
        var settings = ExtractionSettings()
        settings.writers = writers
        settings.fileSystemWidth = min(DiskDefaults.fileSystemWidth, writers)
        settings.stopsOnFirstFailure = options.stopsOnFirstFailure
        settings.progress = options.progress
        settings.duplicates = options.duplicates
        let source = RarContentSource(archive: archive, writers: writers, options: options)
        let record = PlanRecord()
        let catalog = archive.catalog
        // The totals, from the headers, before anything is written (copies are made from the destination: no bytes).
        var expected = (entries: 0, bytes: 0)
        for index in 0..<catalog.count where catalog.version(index) == nil {
            expected.entries += 1
            if catalog.kind(index) == .file {
                let (sum, overflow) = expected.bytes.addingReportingOverflow(Int(clamping: catalog.size(index) ?? 0))
                expected.bytes = overflow ? .max : sum
            }
        }
        options.progress?.addExpected(entries: expected.entries, bytes: expected.bytes)

        let report: ExtractionReport<RarError>
        do throws(ExtractionError<RarError, RarError>) {
            report = try await Extraction.run(into: target, source: source, settings: settings) {
                (planner: inout Planner<RarContentSource>) async throws(RarError) in
                var extractor = RarExtractor(planner: planner, archive: archive, layout: layout, options: options, observer: observer, record: record)
                // The workers decode while the entries are planned (and the writers write).
                async let workers: Void = {
                    if let pool = layout.pool, let budget = layout.budget {
                        await StreamWorkers.run(
                            archive, tables: layout.tables, pool: pool, budget: budget, count: options.maxDecoders ?? DiskDefaults.writers,
                            probe: options.probe
                        )
                    }
                }()
                var failure: RarError?
                do throws(RarError) {
                    try await extractor.planEntries()
                } catch {
                    failure = error
                    // Stop the workers: nothing more will be written.
                    layout.pool?.close()
                    layout.budget?.close()
                    for table in layout.tables {
                        table.fail(from: 0, .cancelled)
                    }
                }
                await workers
                planner = extractor.finish()
                if let failure { throw failure }
            }
        } catch {
            target.close()
            switch error {
            case let .plan(error), let .source(error): throw error
            case let .disk(error): throw RarError(error)
            }
        }
        target.close()

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        for failure in report.failures {
            guard failure.tag >= 0, failure.tag < catalog.count else { continue }
            let error: RarError = switch failure.error {
            case let .disk(error): RarError(error)
            case let .source(error): error
            }
            failures.append(RarExtractionFailure(entry: catalog.entry(failure.tag), path: FilePath(failure.path), error: error))
        }
        failures.sort { $0.entry.index < $1.entry.index }
        return RarSummary(failures: failures, skipped: record.skipped, report: report)
    }

    // MARK: Planning

    private mutating func planEntries() async throws(RarError) {
        for index in 0..<catalog.count {
            if Task.isCancelled { throw .cancelled }
            do throws(RarError) {
                try await plan(index)
            } catch {
                if error.isCancellation || error == .disk(.stopped) || options.stopsOnFirstFailure { throw error }
                let entry = catalog.entry(index)
                record.failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: error))
                releaseChunks(index)
            }
        }
    }

    private func skip(_ index: Int, _ reason: RarSkipReason) {
        let entry = catalog.entry(index)
        observer.onEvent?(.skipped(entry, reason: reason))
        record.skipped.append((entry, reason))
        releaseChunks(index)
    }

    /// A streamed entry not written: its chunks aren't needed.
    private func releaseChunks(_ index: Int) {
        guard case let .streamed(table, file) = layout.plans[index] else { return }
        table.releaseAll(file: Int(file))
    }

    /// Reports an event, its entry made only if someone listens.
    private func event(_ index: Int, _ make: (RarEntry) -> RarExtractionEvent) {
        guard let onEvent = observer.onEvent else { return }
        onEvent(make(catalog.entry(index)))
    }

    /// Cleans `name` into `buffer` as unrar does on Unix (``RarPaths/convertedStart(_:)``: everything up to the last
    /// `/../`, leading `/` and `.`), then as Disk does (empty and `.` components, any `..` left).
    private static func sanitize(_ bytes: RawSpan, into buffer: inout [UInt8]) throws(RarError) -> EntryPath.Sanitized {
        if buffer.count < bytes.byteCount { buffer = [UInt8](repeating: 0, count: bytes.byteCount * 2) }
        let start = RarPaths.convertedStart(bytes)
        var sanitized: EntryPath.Sanitized
        do throws(DiskError) {
            sanitized = try buffer.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
                try EntryPath.sanitize(bytes.extracting(start..<bytes.byteCount), into: &output)
            }
        } catch {
            throw RarError(error)
        }
        if start > 0, !RarPaths.removedOnlyCurrentDirectories(bytes, upTo: start) { sanitized.adjusted = true }
        return sanitized
    }

    /// A hard link's or file copy's target, resolved as unrar resolves it (``RarPaths/target(_:)``).
    private func target(of index: Int) throws(RarError) -> [UInt8] {
        let text = catalog.linkTarget(index) ?? ""
        guard let bytes = RarPaths.target(text) else { throw .missingLinkSource(catalog.path(index), text) }
        return bytes
    }

    /// Plans one entry.
    private mutating func plan(_ index: Int) async throws(RarError) {
        // Older versions of a file: unrar extracts them only with `-ver` (named `name;N`).
        if catalog.version(index) != nil {
            skip(index, .olderVersion)
            return
        }
        let kind = catalog.kind(index)
        let sanitized = try catalog.withPath(index) { (bytes: RawSpan) throws(RarError) in try Self.sanitize(bytes, into: &path) }
        let count = sanitized.count
        guard count > 0 else {
            // A directory named nothing (`.`, `/`) is the destination itself; anything else would be lost silently.
            guard kind == .directory else { throw .disk(.unsafePath(catalog.path(index))) }
            skip(index, .emptyName)
            return
        }
        if sanitized.adjusted { event(index) { .pathAdjusted($0, path: relativePath(path, count)) } }
        let entryPath: EntryPath
        do throws(DiskError) {
            entryPath = try EntryPath(validating: path.span.bytes.extracting(0..<count))
        } catch {
            throw RarError(error)
        }
        let tag = index
        var metadata = EntryMetadata(mode: mode(of: index))
        if options.restoresTimestamps, kind != .symbolicLink || options.restoresLinkTimestamps {
            let times = catalog.times(index)
            metadata.times = EntryTimes(modification: times.modification, creation: times.creation, access: times.access)
        }

        switch kind {
        case .directory:
            event(index) { .creatingDirectory($0, path: relativePath(path, count)) }
            do throws(DiskError) {
                try planner.directory(entryPath, metadata: metadata, tag: tag)
            } catch {
                throw RarError(error)
            }

        case .symbolicLink:
            let target = catalog.linkTarget(index) ?? ""
            guard Self.isSafeLink(target: target, at: path[0..<count]) else {
                skip(index, .unsafeLink)
                return
            }
            event(index) { .linking($0, path: relativePath(path, count), destination: target) }
            do throws(DiskError) {
                try planner.symbolicLink(entryPath, target: target.utf8.span.bytes, metadata: EntryMetadata(times: metadata.times), tag: tag)
            } catch {
                throw RarError(error)
            }

        case .hardLink:
            // Another name for an earlier entry, by its archived path (unrar links what it extracted there; a link to
            // a file copy links the copy).
            let target = try target(of: index)
            event(index) { .hardLinking($0, path: relativePath(path, count), destination: relativePath(target, target.count)) }
            do throws(DiskError) {
                try planner.hardLink(entryPath, toPath: EntryPath(validating: target.span.bytes), tag: tag)
            } catch {
                throw RarError(error)
            }

        case .fileCopy:
            // A copy of an earlier entry (unrar copies what it extracted there): a file of its own with its own
            // metadata, made by Disk after the writers from the destination's file (the data isn't decoded or written
            // again). Duplicates and existing items are decided at its own path, as for any file.
            let target = try target(of: index)
            if archive.copiesLaterEntry(index) { throw .missingLinkSource(catalog.path(index), catalog.linkTarget(index) ?? "") }
            event(index) { .extracting($0, path: relativePath(path, count)) }
            do throws(DiskError) {
                try planner.fileCopy(entryPath, ofPath: EntryPath(validating: target.span.bytes), metadata: metadata, tag: tag)
            } catch {
                throw RarError(error)
            }

        case .file:
            if case let .failed(error) = layout.plans[index] { throw error.named(catalog.path(index)) }
            event(index) { .extracting($0, path: relativePath(path, count)) }
            let entry = Int32(index)
            let contents: RarContentSource.Contents = switch layout.plans[index] {
            case .none, .failed: .init(kind: .empty, entry: entry, table: nil, file: -1)
            case .stored: .init(kind: .stored, entry: entry, table: nil, file: -1)
            case .decoded: .init(kind: .decoded, entry: entry, table: nil, file: -1)
            case let .streamed(table, file): .init(kind: .streamed, entry: entry, table: table, file: file)
            }
            // Disk holds a file to its size. Without a checksum, unrar writes what the data gives and calls it right: so
            // does this (no size given).
            let size: Int? = if case .none = layout.plans[index] { 0 } else { plannedSize(index) }
            do throws(DiskError) {
                try await planner.file(entryPath, size: size, contents: contents, metadata: metadata, tag: tag)
            } catch {
                throw RarError(error)
            }
        }
    }

    /// The size Disk holds a file to: its own, when a checksum will say the data is right (else `nil`: whatever the
    /// data gives).
    private func plannedSize(_ index: Int) -> Int? {
        let record = catalog.records[index]
        guard record.hash >= 0 || record.flags.contains(.hasCRC) else { return nil }
        return catalog.size(record).map { Int(clamping: $0) }
    }

    /// Whether a symbolic link's target stays in the destination by unrar's rules on Unix (`IsRelativeSymlinkSafe`):
    /// not absolute (a Windows drive letter is a relative name here: a junction's `C:/…` is made as it is), and no more
    /// `..` components than the link has directories above it. (Disk's `.withinDestination` checks the rest: targets
    /// through other links.)
    static func isSafeLink(target: String, at path: ArraySlice<UInt8>) -> Bool {
        let bytes = Array(target.utf8)
        guard let first = bytes.first else { return false }
        if first == UInt8(ascii: "/") { return false }
        // `..` components in the target.
        var upward = 0
        for component in bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) where component.elementsEqual("..".utf8) {
            upward += 1
        }
        // The link's directories: its path's components but the last (`.` and `..` don't count; sanitized paths
        // have none).
        let depth = path.split(separator: UInt8(ascii: "/")).count - 1
        return upward <= depth
    }

    /// The mode an entry gets: 0666 for files and 0777 for directories less the umask, as `unar` leaves every RAR
    /// entry (a Windows archive's attributes, the read-only bit included, are ignored by unrar on Unix too); with
    /// `appliesUnixModes`, a Unix archive's mode (special bits only if asked) less the umask, as unrar applies it.
    private func mode(of index: Int) -> UInt16 {
        let record = catalog.records[index]
        let mask: UInt16 = options.keepsSpecialBits ? 0o7777 : 0o777
        if options.appliesUnixModes, record.hostOS == 1 { return UInt16(truncatingIfNeeded: record.attributes) & 0o7777 & mask & ~umask }
        return (record.kind == .directory ? 0o777 : 0o666) & ~umask
    }

    private func relativePath(_ bytes: [UInt8], _ count: Int) -> FilePath {
        FilePath(String(decoding: bytes[0..<count], as: UTF8.self))
    }
}

/// What planning keeps for the end of the extraction: failures planning found, and entries skipped.
final class PlanRecord {
    var failures: [RarExtractionFailure] = []
    var skipped: [(entry: RarEntry, reason: RarSkipReason)] = []
}

/// Decodes every file and checks its checksum, writing nothing (`unrar t`): streams in parallel, each by one task with
/// its own reader and a 1 MiB buffer, each stream's decoder memory taken from a ``DecoderBudget`` first.
enum RarVerifier {
    @concurrent
    static func verify(_ archive: ArchiveStorage, options: RarExtractionOptions) async throws(RarError) -> [RarExtractionFailure] {
        if Task.isCancelled { throw .cancelled }
        let catalog = archive.catalog
        // Each stream's files (a stored file is a stream of its own), in order.
        var streams: [[Int]] = []
        var streamOf: [Int: Int] = [:]
        for index in 0..<catalog.count where catalog.kind(index) == .file {
            let start = archive.streamStart(of: index)
            if let stream = streamOf[start] {
                streams[stream].append(index)
            } else {
                streamOf[start] = streams.count
                streams.append([index])
            }
        }
        let all = streams
        // A stored file's stream needs no window.
        let windows = all.map { files in archive.isInStream(files[0]) ? ExtractionLayout.window(archive, files: files) : 0 }
        let budget = DecoderBudget(capacity: options.decoderMemory, probe: options.probe)
        let next = RelaxedCounter()
        let workers = max(1, min(options.maxDecoders ?? DiskDefaults.writers, all.count))
        // `nil`: cancelled.
        let collected: [RarExtractionFailure]? = await withTaskCancellationHandler {
            await withTaskGroup(of: [RarExtractionFailure]?.self) { group in
                for _ in 0..<workers {
                    group.addTask {
                        var reader = DataReader(archive: archive, probe: options.probe)
                        let buffer = RawStorage(byteCount: 1 << 20)
                        var failures: [RarExtractionFailure] = []
                        while let stream = next.claim(below: all.count) {
                            let window = windows[stream]
                            if window == 0 {
                                budget.pass(stream)
                            } else if await !budget.acquire(stream, bytes: window) {
                                return nil
                            }
                            let found = verify(all[stream], archive: archive, reader: &reader, buffer: buffer, options: options)
                            if window > 0 {
                                budget.release(window)
                                // The window this stream made goes with its budget.
                                if window - ExtractionLayout.decoderOverhead > StreamWorkers.keptWindow { reader = DataReader(archive: archive, probe: options.probe) }
                            }
                            guard let found else { return nil }
                            failures += found
                        }
                        return failures
                    }
                }
                var all: [RarExtractionFailure] = []
                var cancelled = false
                for await failures in group {
                    if let failures { all += failures } else { cancelled = true }
                }
                return cancelled ? nil : all
            }
        } onCancel: {
            budget.close()
        }
        guard let collected, !Task.isCancelled else { throw .cancelled }
        return collected.sorted { $0.entry.index < $1.entry.index }
    }

    /// One stream: its files' failures, or `nil` if the task was cancelled (checked once per buffer).
    private static func verify(
        _ files: [Int], archive: ArchiveStorage, reader: inout DataReader, buffer: RawStorage, options: RarExtractionOptions
    ) -> [RarExtractionFailure]? {
        let catalog = archive.catalog
        var failures: [RarExtractionFailure] = []
        func fail(_ index: Int, _ error: RarError) {
            let entry = catalog.entry(index)
            failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: error.named(entry.path)))
        }
        for (offset, index) in files.enumerated() {
            do throws(RarError) {
                if let error = ExtractionLayout.failure(archive, index, options: options, alone: files.count == 1) { throw error }
                try reader.start(index, continuing: offset > 0)
                var checksum = DataChecksum(catalog, index)
                var more = true
                while more {
                    if Task.isCancelled { return nil }
                    // Unsafe: an output span over the task's own buffer. Safe: only this task uses it.
                    let count = try unsafe buffer.withOutputRawSpan(overwriting: 0..<buffer.byteCount) { output throws(RarError) -> Int in
                        while output.freeCapacity > 0 {
                            more = try reader.read(into: &output)
                            if !more { break }
                        }
                        return output.byteCount
                    }
                    checksum.update(buffer.bytes(0..<count))
                    options.afterBuffer?()
                }
                try checksum.check()
            } catch {
                fail(index, error)
                // A checksum mismatch leaves the stream's window right; anything else ends the stream.
                switch error {
                case .crcMismatch, .hashMismatch: continue
                default: break
                }
                if !catalog.data(index).isStored {
                    for later in files[(offset + 1)...] {
                        fail(later, error)
                    }
                    return failures
                }
            }
        }
        return failures
    }
}
