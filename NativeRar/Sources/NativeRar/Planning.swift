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
    /// Owner and group names looked up for ``RarExtractionOptions/restoresOwnership``, each once, by their bytes.
    private var users: [[UInt8]: UInt32?] = [:]
    private var groups: [[UInt8]: UInt32?] = [:]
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
    }

    private consuming func finish() -> Planner<RarContentSource> {
        planner
    }

    @concurrent
    static func extract(
        _ archive: ArchiveStorage, into target: Destination, options: RarExtractionOptions, observer: RarExtractionObserver
    ) async throws(RarError) -> RarSummary {
        let layout = ExtractionLayout(archive, options: options)
        let catalog = archive.catalog
        // The totals, from the headers, before anything is written (copies are made from the destination: no bytes):
        // for progress, and for Disk, which starts no more writers than the work can use.
        var expected = ExpectedWork()
        for index in 0..<catalog.count where catalog.version(index) == nil {
            expected.addEntry(fileBytes: catalog.kind(index) == .file ? catalog.size(index) ?? 0 : nil)
        }
        var settings = options.disk
        settings.writers = max(1, settings.writers)
        settings.fileSystemWidth = min(settings.fileSystemWidth, settings.writers)
        settings.expectedWork = expected
        settings.progress?.addExpected(expected)
        let source = RarContentSource(archive: archive, writers: settings.writers, options: options)
        let record = PlanRecord()
        // The most decoder memory either budget granted at once (the workers' and the writers' own), for tests.
        defer {
            if let probe = options.probe {
                probe.held(max(layout.budget?.largestHeld ?? 0, source.state.windows.largestHeld))
            }
        }

        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: RarError.init) {
            (planner: inout Planner<RarContentSource>) async throws(RarError) in
            var extractor = RarExtractor(planner: planner, archive: archive, layout: layout, options: options, observer: observer, record: record)
            var failure: RarError?
            do throws(RarError) {
                // The workers decode while the entries are planned (and the writers write).
                let tables = layout.tables, pool = layout.pool, budget = layout.budget
                try await withBackgroundWork {
                    guard let pool, let budget else { return }
                    await StreamWorkers.run(
                        archive, tables: tables, pool: pool, budget: budget, count: options.maxDecoders ?? DiskDefaults.writers,
                        maximumDictionarySize: options.maximumDictionarySize, probe: options.probe
                    )
                } stoppingWith: {
                    // Planning failed: nothing more will be written, so the workers stop.
                    pool?.close()
                    budget?.close()
                    for table in tables {
                        table.fail(from: 0, .cancelled)
                    }
                } _: { () async throws(RarError) in
                    try await extractor.planEntries()
                }
            } catch {
                failure = error
            }
            planner = extractor.finish()
            if let failure { throw failure }
        }

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        for failure in report.failures {
            guard failure.tag >= 0, failure.tag < catalog.count else { continue }
            failures.append(RarExtractionFailure(entry: catalog.entry(failure.tag), path: FilePath(failure.path), error: failure.error.flattened(RarError.init)))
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
                if error.isCancellation || error == .disk(.stopped) || options.disk.stopsOnFirstFailure { throw error }
                let entry = catalog.entry(index)
                record.failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: error))
                releaseChunks(index)
            }
        }
    }

    private func skip(_ index: Int, _ reason: RarSkipReason) {
        let skipped = RarSkippedEntry(entry: catalog.entry(index), reason: reason)
        observer.onEvent?(.skipped(skipped))
        record.skipped.append(skipped)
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
        // Before `path` is borrowed below (`entryPath`): resolving may look a name up and remember it.
        var owner: Owner?
        if options.restoresOwnership {
            let rare = catalog.records[index].rare
            if rare >= 0, let stored = catalog.rare[Int(rare)].owner { owner = resolve(stored) }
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
            metadata.times = catalog.times(index)
        }
        metadata.owner = owner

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

    /// The mode an entry gets, before Disk takes the umask from it (``RarArchive/destinationOptions(_:quarantine:)``:
    /// `.umask`) and strips the special bits unless ``RarExtractionOptions/keepsSpecialBits``: 0666 for files and 0777
    /// for directories, as `unar` leaves every RAR entry (a Windows archive's attributes, the read-only bit included,
    /// are ignored by unrar on Unix too); with `appliesUnixModes`, a Unix archive's mode, as unrar applies it.
    private func mode(of index: Int) -> UInt16 {
        let record = catalog.records[index]
        if options.appliesUnixModes, record.hostOS == 1 { return UInt16(truncatingIfNeeded: record.attributes) & 0o7777 }
        return record.kind == .directory ? 0o777 : 0o666
    }

    /// unrar's `SetUnixOwner`: a stored name that names a user (group) here gives its ID, else the stored ID; neither,
    /// and the owner isn't restored. (Disk restores owners only as root.) Names are looked up by their stored bytes.
    private mutating func resolve(_ owner: RarOwner) -> Owner? {
        var user = owner.userID
        if let name = owner.userNameBytes {
            if users[name] == nil { users[name] = OwnerLookup.id(of: name, isGroup: false) }
            if let found = users[name] ?? nil { user = found }
        }
        var group = owner.groupID
        if let name = owner.groupNameBytes {
            if groups[name] == nil { groups[name] = OwnerLookup.id(of: name, isGroup: true) }
            if let found = groups[name] ?? nil { group = found }
        }
        guard let user, let group else { return nil }
        return Owner(user: user, group: group)
    }

    private func relativePath(_ bytes: [UInt8], _ count: Int) -> FilePath {
        FilePath(String(decoding: bytes[0..<count], as: UTF8.self))
    }
}

/// What planning keeps for the end of the extraction: failures planning found, and entries skipped.
final class PlanRecord {
    var failures: [RarExtractionFailure] = []
    var skipped: [RarSkippedEntry] = []
}

/// Decodes every file and checks its checksum, writing nothing (`unrar t`): streams in parallel, each by one task with
/// its own reader and a 1 MiB buffer, each stream's decoder memory taken from an `AsyncOrderedByteBudget` first (in
/// stream order, as extraction's workers take theirs).
enum RarVerifier {
    /// A worker's state: its reader, its buffer, the failures it found, and whether it saw cancellation (then it
    /// checks nothing more: every stream it claims after passes its ticket).
    struct Worker: ~Copyable {
        var reader: DataReader
        let buffer = RawStorage(byteCount: 1 << 20)
        var failures: [RarExtractionFailure] = []
        var cancelled = false
    }

    @concurrent
    static func verify(_ archive: ArchiveStorage, options: RarExtractionOptions) async throws(RarError) -> [RarExtractionFailure] {
        if Task.isCancelled { throw .cancelled }
        // Each stream's files (a stored file is a stream of its own), in order.
        let all = StreamGroups(archive)
        let budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
        defer { options.probe?.held(budget.largestHeld) }
        let results = await forEachClaimed(all.count, workers: options.maxDecoders ?? DiskDefaults.writers) {
            Worker(reader: DataReader(archive: archive, maximumDictionarySize: options.maximumDictionarySize, probe: options.probe))
        } onCancel: {
            budget.close()
        } _: { @concurrent stream, worker in
            let files = all.files(stream)
            // A stored file's stream needs no window.
            let window = archive.isInStream(files.first!) ? ExtractionLayout.window(archive, files: files) : 0
            // After cancellation nothing more is checked, but every ticket is still used: a later stream's worker may
            // be waiting for its turn.
            if window == 0 || worker.cancelled {
                budget.pass(stream)
                if worker.cancelled { return }
            } else if await !budget.acquire(stream, bytes: window) {
                worker.cancelled = true
                return
            }
            let found = verify(files, archive: archive, reader: &worker.reader, buffer: worker.buffer, options: options)
            if window > 0 {
                budget.release(window)
                // The window this stream made goes with its budget.
                if window - ExtractionLayout.decoderOverhead > StreamWorkers.keptWindow { worker.reader.releaseMemory() }
            }
            if let found { worker.failures += found } else { worker.cancelled = true }
        } finish: { worker in
            worker.cancelled ? nil : worker.failures
        }
        var collected: [RarExtractionFailure] = []
        for result in results {
            // A worker that saw cancellation: the list would be partial.
            guard let failures = result else { throw .cancelled }
            collected += failures
        }
        if Task.isCancelled { throw .cancelled }
        return collected.sorted { $0.entry.index < $1.entry.index }
    }

    /// One stream: its files' failures, or `nil` if the task was cancelled (checked once per buffer).
    private static func verify(
        _ files: ArraySlice<Int>, archive: ArchiveStorage, reader: inout DataReader, buffer: RawStorage, options: RarExtractionOptions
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
                try checksum.check(overrun: reader.overrun)
            } catch {
                fail(index, error)
                // A checksum mismatch leaves the stream's window right; anything else ends the stream.
                switch error {
                case .crcMismatch, .hashMismatch: continue
                default: break
                }
                if !catalog.data(index).isStored {
                    for later in files.dropFirst(offset + 1) {
                        fail(later, error)
                    }
                    return failures
                }
            }
        }
        return failures
    }
}

/// Users and groups by name, for restoring RAR owners.
package enum OwnerLookup {
    /// A user's or group's ID by name (`getpwnam_r`, `getgrnam_r`), or `nil`: the name's bytes as stored (a C string:
    /// one with a NUL in it names nothing).
    package static func id(of name: [UInt8], isGroup: Bool) -> UInt32? {
        guard !name.contains(0) else { return nil }
        // The name as a C string: its bytes and a NUL.
        var cName = name.map { CChar(bitPattern: $0) }
        cName.append(0)
        var buffer = [CChar](repeating: 0, count: 16384)
        if isGroup {
            var entry = unsafe group()
            var result: UnsafeMutablePointer<group>?
            // Unsafe: C calls with pointers to locals. Safe: `cName` is NUL-terminated; `entry`, `buffer` and `result`
            // outlive the call, which writes only within `buffer.count`.
            let found = unsafe getgrnam_r(cName, &entry, &buffer, buffer.count, &result)
            return unsafe found == 0 && result != nil ? entry.gr_gid : nil
        }
        var entry = unsafe passwd()
        var result: UnsafeMutablePointer<passwd>?
        // Unsafe and safe: as above.
        let found = unsafe getpwnam_r(cName, &entry, &buffer, buffer.count, &result)
        return unsafe found == 0 && result != nil ? entry.pw_uid : nil
    }
}
