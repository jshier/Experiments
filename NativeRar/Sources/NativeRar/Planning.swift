internal import Bytes
internal import BytesAsync
internal import Disk
#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#endif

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
    /// With a subset: the hidden files written for selected hard links and copies (``planSource(_:)``), by entry.
    private var sourceTokens: [Int: EntryToken] = [:]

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
        let record = PlanRecord()
        for index in 0..<catalog.count where catalog.version(index) == nil {
            if let subset = options.subset {
                switch subset.membership(of: index) {
                case .selected: break
                // Sources made hidden are counted in the progress as they're made (files and copies; nothing else is).
                case .source where catalog.kind(index) == .file || catalog.kind(index) == .fileCopy: break
                default: continue
                }
            }
            expected.addEntry(fileBytes: catalog.kind(index) == .file ? catalog.size(index) ?? 0 : nil)
        }
        if let subset = options.subset { record.resolveLinks(archive, subset) }
        // Clamped as Disk starts them, so the source's per-writer slots match.
        let settings = options.disk.scheduled(for: expected)
        settings.progress?.addExpected(expected)
        let source = RarContentSource(archive: archive, writers: settings.writers, options: options)
        // The most decoder memory either budget granted at once (the workers' and the writers' own), for tests.
        defer {
            if let probe = options.probe {
                probe.held(max(layout.budget?.largestHeld ?? 0, source.state.windows.largestHeld))
            }
        }

        var report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: RarError.init) {
            (planner: inout Planner<RarContentSource>) async throws(RarError) in
            var extractor = RarExtractor(planner: planner, archive: archive, layout: layout, options: options, observer: observer, record: record)
            var failure: RarError?
            do throws(RarError) {
                // The workers decode while the entries are planned (and the writers write).
                let tables = layout.tables, pool = layout.pool, budget = layout.budget, packedChecks = source.state.packedChecks
                try await withBackgroundWork {
                    guard let pool, let budget else { return }
                    await StreamWorkers.run(
                        archive, tables: tables, pool: pool, budget: budget, count: layout.decoders,
                        maximumDictionarySize: options.maximumDictionarySize, probe: options.probe, packedChecks: packedChecks,
                        readsWhole: options.readsWhole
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
                // The first pass is over (planned, every worker done). Streams that needed a larger PPMd model than
                // they could take are decoded again, their deferred files queued again.
                if let pool, let budget {
                    try await extractor.secondPass(tables, pool: pool, budget: budget, packedChecks: packedChecks)
                }
            } catch {
                failure = error
            }
            planner = extractor.finish()
            if let failure { throw failure }
        }

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        failures += report.entryFailures(count: catalog.count) { index, path, error in
            RarExtractionFailure(entry: catalog.entry(index), path: path, error: error)
        }
        if let subset = options.subset { record.accountSources(&failures, &report, subset, catalog) }
        failures.sort { $0.entry.index < $1.entry.index }
        return RarSummary(failures: failures, skipped: record.skipped, warnings: source.state.packedChecks.warnings(archive), report: report)
    }

    // MARK: Planning

    private mutating func planEntries() async throws(RarError) {
        for index in 0..<catalog.count {
            if Task.isCancelled { throw .cancelled }
            do throws(RarError) {
                if let subset = options.subset {
                    switch subset.membership(of: index) {
                    case .selected: try await plan(index)
                    case .source: try await planSource(index)
                    // Not planned, checked, or announced (its chunks, if decoded, went back at layout).
                    case .none: continue
                    }
                    continue
                }
                try await plan(index)
            } catch {
                if options.disk.stops(for: error) { throw error }
                releaseChunks(index)
                // A hidden source's failure is the selected entries' that need it (they throw it when planned).
                if let subset = options.subset, subset.membership(of: index) == .source {
                    record.failedSources[index] = error
                    continue
                }
                let entry = catalog.entry(index)
                record.failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: error))
            }
        }
    }

    /// The second pass, for streams the first deferred (`StreamTable.deferStream(from:)`: a RAR 1.5–4.x PPMd block
    /// asked for a larger model than the stream's share, and the budget hadn't it free). Nothing waits mid-stream for
    /// memory in the first pass, so this is where those streams get it:
    ///
    /// 1. Every file of the deferred streams is released (written, or deferred and parked by Disk, or never queued).
    /// 2. Disk's parked files (``Planner/deferredTags()``) are the ones written again; each deferred stream gets a
    ///    table of its files over the pool's spare segment, its share the whole stream's window with the largest model
    ///    (so it can't defer again), from the same budget, in stream order. Its files not written again (written in the
    ///    first pass, dropped, failed) are released before any worker starts, so no chunk waits for a writer that never
    ///    comes.
    /// 3. The workers decode those streams while Disk queues the files again (``Planner/requeueDeferred(_:)``): the
    ///    writers write them as their chunks come. Run one after the other, a stream longer than its reservation would
    ///    wait in the pool with no writer to free a buffer.
    private mutating func secondPass(
        _ tables: [StreamTable], pool: AsyncSegmentBufferPool, budget: AsyncOrderedByteBudget, packedChecks: PackedChecksumLog
    ) async throws(RarError) {
        var deferred: [StreamTable] = []
        for table in tables where table.deferredFrom != nil {
            deferred.append(table)
        }
        guard !deferred.isEmpty else { return }
        for table in deferred {
            await table.waitUntilReleased()
        }
        let tags = planner.deferredTags()
        var retries: [Int: (table: StreamTable, file: Int32)] = [:]
        var retryTables: [StreamTable] = []
        retryTables.reserveCapacity(deferred.count)
        let wanted = Set(tags)
        for (number, table) in deferred.enumerated() {
            let files = table.files
            var sizes = [Int]()
            sizes.reserveCapacity(files.count)
            for file in files.indices {
                sizes.append(table.fileStarts[file + 1] - table.fileStarts[file])
            }
            // The whole stream's window (its prefix decoded again), the largest model in place of the peeked one.
            let model = DataReader.maximumPPMdModel
            let window = ExtractionLayout.window(archive, files: files) - archive.ppmdModel(files[0]) + model
            let retry = StreamTable(
                segment: tables.count + number, files: files, sizes: sizes, chunkSize: table.chunkSize, window: window, ppmdModel: model,
                rar4: true, deferrable: false, pool: pool, probe: options.probe
            )
            options.probe?.tables(retry.footprint)
            for (local, index) in files.enumerated() {
                if wanted.contains(index) {
                    retries[index] = (retry, Int32(local))
                } else {
                    retry.releaseAll(file: local)
                }
            }
            retryTables.append(retry)
        }
        let archive = archive, options = options, decoders = layout.decoders
        do throws(RarError) {
            try await withBackgroundWork {
                await StreamWorkers.run(
                    archive, tables: retryTables, pool: pool, budget: budget, count: decoders,
                    maximumDictionarySize: options.maximumDictionarySize, probe: options.probe, packedChecks: packedChecks,
                    readsWhole: options.readsWhole
                )
            } stoppingWith: {
                // Stopped before every file was queued again: the workers stop.
                pool.close()
                budget.close()
                for table in retryTables {
                    table.fail(from: 0, .cancelled)
                }
            } _: { () async throws(RarError) in
                try await rethrowingAsync(as: RarError.init) { () async throws(DiskError) in
                    try await planner.requeueDeferred { (tag: Int) throws(EntryError<RarError>) -> RarContentSource.Contents in
                        guard let (table, file) = retries.removeValue(forKey: tag) else { throw .source(.cancelled) }
                        return .init(kind: .streamed, entry: Int32(tag), table: table, file: file)
                    }
                }
            }
        } catch {
            // The files not queued again: no writer will release them.
            for (_, retry) in retries {
                retry.table.releaseAll(file: Int(retry.file))
            }
            throw error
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
        var sanitized = try rethrowing(as: RarError.init) { () throws(DiskError) in
            try buffer.withOutputRawSpan(overwritingFrom: 0) { output throws(DiskError) in
                try EntryPath.sanitize(bytes.extracting(start..<bytes.byteCount), into: &output)
            }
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
        // `from:`: the path borrows the name's bytes, so the closure is given them.
        let entryPath = try rethrowing(as: RarError.init, from: path.span.bytes.extracting(0..<count)) {
            bytes throws(DiskError) in try EntryPath(validating: bytes)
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
            _ = try rethrowing(as: RarError.init) { () throws(DiskError) in
                try planner.directory(entryPath, metadata: metadata, tag: tag)
            }

        case .symbolicLink:
            let target = catalog.linkTarget(index) ?? ""
            guard Self.isSafeLink(target: target, at: path[0..<count]) else {
                skip(index, .unsafeLink)
                return
            }
            event(index) { .linking($0, path: relativePath(path, count), destination: target) }
            _ = try rethrowing(as: RarError.init) { () throws(DiskError) in
                try planner.symbolicLink(entryPath, target: target.utf8.span.bytes, metadata: EntryMetadata(times: metadata.times), tag: tag)
            }

        case .hardLink:
            // Another name for an earlier entry, by its archived path (unrar links what it extracted there; a link to
            // a file copy links the copy).
            let target = try target(of: index)
            // With a subset: by the selected entry its target comes to, or from a hidden source (``SubsetLink``).
            let how = record.links[index] ?? .byTarget
            let source: EntryToken? = switch how {
            case let .file(file), let .copy(file): try sourceToken(file, for: index)
            default: nil
            }
            var linkedPath = target
            if case let .byPath(named) = how, let resolved = catalog.withPath(named, { RarPaths.destination($0) }) { linkedPath = resolved }
            if case let .symbolicLink(link) = how {
                // The unselected symbolic link it names, made as a symbolic link of its own at the link's path.
                let text = catalog.linkTarget(link) ?? ""
                guard Self.isSafeLink(target: text, at: path[0..<count]) else {
                    skip(index, .unsafeLink)
                    return
                }
                event(index) { .linking($0, path: relativePath(path, count), destination: text) }
                let times = options.restoresTimestamps && options.restoresLinkTimestamps ? catalog.times(link) : EntryTimes()
                _ = try rethrowing(as: RarError.init) { () throws(DiskError) in
                    try planner.symbolicLink(entryPath, target: text.utf8.span.bytes, metadata: EntryMetadata(times: times), tag: tag)
                }
                return
            }
            event(index) { .hardLinking($0, path: relativePath(path, count), destination: relativePath(target, target.count)) }
            try rethrowing(as: RarError.init) { () throws(DiskError) in
                if let source {
                    try planner.hardLink(entryPath, to: source, tag: tag)
                } else {
                    try planner.hardLink(entryPath, toPath: EntryPath(validating: linkedPath.span.bytes), tag: tag)
                }
            }

        case .fileCopy:
            // A copy of an earlier entry (unrar copies what it extracted there): a file of its own with its own
            // metadata, made by Disk after the writers from the destination's file (the data isn't decoded or written
            // again). Duplicates and existing items are decided at its own path, as for any file.
            let target = try target(of: index)
            if archive.copiesLaterEntry(index) { throw .missingLinkSource(catalog.path(index), catalog.linkTarget(index) ?? "") }
            // With a subset: from the file its data comes from (planned for it, or hidden).
            let source: EntryToken? = if case let .file(file) = record.links[index] { try sourceToken(file, for: index) } else { nil }
            event(index) { .extracting($0, path: relativePath(path, count)) }
            try rethrowing(as: RarError.init) { () throws(DiskError) in
                if let source {
                    try planner.fileCopy(entryPath, of: source, metadata: metadata, tag: tag)
                } else {
                    try planner.fileCopy(entryPath, ofPath: EntryPath(validating: target.span.bytes), metadata: metadata, tag: tag)
                }
            }

        case .file:
            if case let .failed(error) = layout.plans[index] { throw error.named(catalog.path(index)) }
            event(index) { .extracting($0, path: relativePath(path, count)) }
            let (contents, size) = fileContents(index)
            // A subset's links and copies made from it need its token.
            let linked = record.tokenFiles.contains(index)
            let token = try await rethrowingAsync(as: RarError.init) { () throws(DiskError) in
                try await planner.file(entryPath, size: size, contents: contents, metadata: metadata, hardLinked: linked, tag: tag)
            }
            if linked { sourceTokens[index] = token }
        }
    }

    /// A file's contents for its writer, and the size Disk holds it to. Without a checksum, unrar writes what the data
    /// gives and calls it right: so does this (no size given).
    private func fileContents(_ index: Int) -> (RarContentSource.Contents, Int?) {
        let entry = Int32(index)
        let contents: RarContentSource.Contents = switch layout.plans[index] {
        case .none, .failed: .init(kind: .empty, entry: entry, table: nil, file: -1)
        case .stored: .init(kind: .stored, entry: entry, table: nil, file: -1)
        case .decoded: .init(kind: .decoded, entry: entry, table: nil, file: -1)
        case let .streamed(table, file): .init(kind: .streamed, entry: entry, table: table, file: file)
        }
        let size: Int? = if case .none = layout.plans[index] { 0 } else { plannedSize(index) }
        return (contents, size)
    }

    /// An unselected entry that selected hard links and copies are made from (an ``EntrySubset`` source), not
    /// announced: a file written under a hidden name, or a file copy (a selected hard link's target) made hidden from
    /// its own source, with its own metadata; its token kept for them. Anything else is passed over (not needed).
    private mutating func planSource(_ index: Int) async throws(RarError) {
        let kind = catalog.kind(index)
        guard kind == .file || kind == .fileCopy, catalog.version(index) == nil else {
            releaseChunks(index)
            return
        }
        var metadata = EntryMetadata(mode: mode(of: index))
        if options.restoresTimestamps { metadata.times = catalog.times(index) }
        if kind == .fileCopy {
            guard case let .file(file) = archive.subsetLink(of: index, isSelected: { options.subset?.membership(of: $0) == .selected }),
                  let source = try sourceToken(file, for: index) else {
                throw .missingLinkSource(catalog.path(index), catalog.linkTarget(index) ?? "")
            }
            let token = try rethrowing(as: RarError.init) { () throws(DiskError) in
                try planner.hiddenCopy(of: source, metadata: metadata, tag: index)
            }
            sourceTokens[index] = token
            record.hiddenCopies.append(index)
            return
        }
        if case let .failed(error) = layout.plans[index] { throw error.named(catalog.path(index)) }
        let (contents, size) = fileContents(index)
        let token = try await rethrowingAsync(as: RarError.init) { () async throws(DiskError) in
            try await planner.hiddenFile(size: size, contents: contents, metadata: metadata, tag: index)
        }
        sourceTokens[index] = token
        record.hiddenFiles.append((index, size ?? Int(clamping: catalog.size(index) ?? 0)))
    }

    /// The token of `source`, the entry a selected hard link or copy at `index` (or a hidden copy) is made from.
    ///
    /// - Throws: The source's own failure, if it failed (named by its archived path); else
    ///   ``RarError/missingLinkSource(_:_:)`` if it wasn't made (not among the subset's sources, or dropped).
    private func sourceToken(_ source: Int, for index: Int) throws(RarError) -> EntryToken? {
        if let token = sourceTokens[source], token != .none { return token }
        if let error = record.failedSources[source] { throw error }
        throw .missingLinkSource(catalog.path(index), catalog.linkTarget(index) ?? "")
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
        if options.appliesUnixModes, record.hostOS == 1 { return UnixMode.permissionBits(UInt32(truncatingIfNeeded: record.attributes)) }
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

    // With a subset (``RarExtractionOptions/subset``):

    /// How each selected hard link and copy is made, and each unselected copy a selected hard link names.
    var links: [Int: SubsetLink] = [:]
    /// Files whose tokens links and copies need: selected ones are planned for them.
    var tokenFiles: Set<Int> = []
    /// The selected entries each source is made for (through a hidden copy too).
    var users: [Int: [Int]] = [:]
    /// Sources that failed when planned, and why.
    var failedSources: [Int: RarError] = [:]
    /// Hidden files written (entry, planned size) and hidden copies made: not in the report.
    var hiddenFiles: [(index: Int, size: Int)] = []
    var hiddenCopies: [Int] = []

    /// Resolves every selected hard link and copy (``SubsetLink``), before planning.
    func resolveLinks(_ archive: ArchiveStorage, _ subset: EntrySubset) {
        let catalog = archive.catalog
        let isSelected = { (index: Int) in subset.membership(of: index) == .selected }
        for index in 0..<min(subset.lastNeeded + 1, catalog.count) where isSelected(index) {
            guard catalog.kind(index) == .hardLink || catalog.kind(index) == .fileCopy else { continue }
            let how = archive.subsetLink(of: index, isSelected: isSelected)
            links[index] = how
            switch how {
            case let .file(file):
                tokenFiles.insert(file)
                if !isSelected(file) { users[file, default: []].append(index) }
            case let .copy(copy):
                users[copy, default: []].append(index)
                if case let .file(file) = archive.subsetLink(of: copy, isSelected: isSelected) {
                    tokenFiles.insert(file)
                    if !isSelected(file) { users[file, default: []].append(index) }
                }
            default:
                break
            }
        }
    }

    /// Makes hidden sources invisible in the summary: a source's failure (none is an entry the caller selected) is
    /// given to the selected entries that need it, named by its archived path, in place of theirs (a missing hidden
    /// name); the sources made aren't counted in the report.
    func accountSources(_ failures: inout [RarExtractionFailure], _ report: inout ExtractionReport<RarError>, _ subset: EntrySubset, _ catalog: Catalog) {
        var errors = failedSources
        failures.removeAll { failure in
            guard subset.membership(of: failure.entry.index) != .selected else { return false }
            if errors[failure.entry.index] == nil { errors[failure.entry.index] = failure.error }
            return true
        }
        for (source, error) in errors.sorted(by: { $0.key < $1.key }) {
            for user in users[source] ?? [] {
                if let at = failures.firstIndex(where: { $0.entry.index == user }) {
                    failures[at] = RarExtractionFailure(entry: failures[at].entry, path: failures[at].path, error: error)
                } else {
                    let entry = catalog.entry(user)
                    failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: error))
                }
            }
        }
        for (index, size) in hiddenFiles where errors[index] == nil {
            report.files -= 1
            report.fileBytes -= size
        }
        for index in hiddenCopies where errors[index] == nil {
            report.files -= 1
        }
    }
}

/// Decodes every file and checks its checksum, writing nothing (`unrar t`): streams in parallel, each by one task with
/// its own reader and a 256 KiB buffer, each stream's decoder memory taken from an `AsyncOrderedByteBudget` first (in
/// stream order, as extraction's workers take theirs); or in order on
/// the calling task when one worker would do it all.
enum RarVerifier {
    /// A worker's state: its reader, its buffer, the failures it found, whether it saw cancellation (then it checks
    /// nothing more: every stream it claims after passes its ticket), and the decoder memory it holds from the budget.
    struct Worker: ~Copyable {
        var reader: DataReader
        let buffer = RawStorage(byteCount: 1 << 18)
        var failures: [RarExtractionFailure] = []
        var cancelled = false
        /// Streams whose PPMd model outgrew what their share paid for: verified again after the others.
        var retry: [Int] = []
        /// The budget's bytes the worker holds, for the decoder memory its last stream made (its window and PPMd
        /// model): kept across streams while the next fits in them, so a model or window isn't freed and made again
        /// for every small stream (S3's 3,922 files of 25 MiB models).
        var held = 0
        /// Whether that memory is RAR 1.5–4.x's decoder's (or RAR5's): a stream of the other decoder needs its own.
        var heldRAR4 = false

        /// Gives back the held bytes, with the decoder memory they paid for when it's large.
        mutating func giveBack(to budget: AsyncOrderedByteBudget) {
            guard held > 0 else { return }
            budget.release(held)
            // A large window or model goes back with its budget.
            if held - ExtractionLayout.decoderOverhead > StreamWorkers.keptWindow { reader.releaseMemory() }
            held = 0
        }
    }

    @concurrent
    static func verify(
        _ archive: ArchiveStorage, options: RarExtractionOptions, packedChecks: PackedChecksumLog
    ) async throws(RarError) -> [RarExtractionFailure] {
        if Task.isCancelled { throw .cancelled }
        // No more than the streams, at least 1 (a hostile or mistaken count, `Int.max` or negative, means as many as
        // there is work for).
        let workers = max(1, min(options.decoders(into: .memory), StreamFiles.count(archive)))
        var failures = workers == 1
            ? try verifyInOrder(archive, options: options, packedChecks: packedChecks)
            : try await verifyInParallel(archive, workers: workers, options: options, packedChecks: packedChecks)
        // RAR 4.x Unix links whose target (their data) doesn't match their CRC-32: unrar reports a checksum error.
        for index in 0..<archive.catalog.count where archive.catalog.records[index].flags.contains(.linkChecksumMismatch) {
            let entry = archive.catalog.entry(index)
            failures.append(RarExtractionFailure(
                entry: entry, path: FilePath(entry.path), error: .crcMismatch(
                    entry.path, expected: archive.catalog.records[index].crc, actual: CRC32.checksum(Array((entry.linkTarget ?? "").utf8).span.bytes)
                )
            ))
        }
        if Task.isCancelled { throw .cancelled }
        if failures.count > 1 { failures.sort { $0.entry.index < $1.entry.index } }
        return failures
    }

    /// Verifies on the calling task, one stream after another: a single stream, or a caller's one decoder. Nothing the
    /// parallel form shares between workers is made (the streams' and batches' arrays, the budget, the claims, the
    /// workers' results), which was most of a verification's allocations and of the runtime's type records behind the
    /// process's first. The memory's rules are the budget's, for one holder: a stream's share is taken after the last
    /// one's is given back, unless that covers it.
    private static func verifyInOrder(
        _ archive: ArchiveStorage, options: RarExtractionOptions, packedChecks: PackedChecksumLog
    ) throws(RarError) -> [RarExtractionFailure] {
        var failures: [RarExtractionFailure] = []
        var reader = DataReader(
            archive: archive, maximumDictionarySize: options.maximumDictionarySize, probe: options.probe, packedChecks: packedChecks,
            readsWhole: true
        )
        let buffer = RawStorage(byteCount: 1 << 18)
        // The share held for the decoder memory the last stream made, the PPMd model in it, and which decoder's it is
        // (as `Worker`'s); and the largest.
        var held = 0, heldModel = 0, heldRAR4 = false
        var largestHeld = 0
        defer { if let probe = options.probe { probe.held(largestHeld) } }
        for start in 0..<archive.catalog.count {
            guard let files = StreamFiles(archive, startingAt: start) else { continue }
            var limited = false
            if archive.isInStream(start) {
                let window = ExtractionLayout.window(archive, files: files), peeked = archive.ppmdModel(start)
                let model = options.budgetsPeekedModel ? peeked : 0
                let rar4 = archive.catalog.data(start).rar4Version != nil
                // The model kept may be larger than this stream's: it counts at its size, and limits the stream.
                if held > 0, rar4 == heldRAR4, window - peeked + max(peeked, heldModel) <= held {
                    heldModel = max(model, heldModel)
                } else {
                    giveBack(&held, &reader)
                    held = window
                    heldModel = model
                    heldRAR4 = rar4
                    largestHeld = max(largestHeld, held)
                }
                if rar4 {
                    reader.limitPPMd(to: heldModel)
                    limited = reader.ppmdLimit < DataReader.maximumPPMdModel
                }
            }
            guard var found = verify(files, archive: archive, reader: &reader, buffer: buffer, options: options) else { throw .cancelled }
            if limited, found.contains(where: \.error.isLimitExceeded) {
                // A model larger than the share paid for (a later block's): the stream again, with a share for the
                // decoder's whole limit.
                giveBack(&held, &reader)
                let share = ExtractionLayout.window(archive, files: files) - archive.ppmdModel(start) + DataReader.maximumPPMdModel
                largestHeld = max(largestHeld, share)
                reader.releaseMemory()
                reader.limitPPMd(to: DataReader.maximumPPMdModel)
                guard let again = verify(files, archive: archive, reader: &reader, buffer: buffer, options: options) else { throw .cancelled }
                found = again
                reader.releaseMemory()
            }
            // Nothing appended, no type records made for the array, while files are intact.
            if !found.isEmpty { failures += found }
            // Only memory that would be freed is worth holding (as below).
            if held - ExtractionLayout.decoderOverhead <= StreamWorkers.keptWindow { giveBack(&held, &reader) }
        }
        return failures
    }

    /// Gives back a share, with the decoder memory it paid for when it's large (``Worker/giveBack(to:)``).
    private static func giveBack(_ held: inout Int, _ reader: inout DataReader) {
        if held - ExtractionLayout.decoderOverhead > StreamWorkers.keptWindow { reader.releaseMemory() }
        held = 0
    }

    /// Verifies on `workers` tasks, each claiming the next batch of streams.
    private static func verifyInParallel(
        _ archive: ArchiveStorage, workers: Int, options: RarExtractionOptions, packedChecks: PackedChecksumLog
    ) async throws(RarError) -> [RarExtractionFailure] {
        // Each stream's files (a stored file is a stream of its own), in order.
        let all = StreamGroups(archive)
        let batches = options.batchesStreams ? Self.batches(all, archive: archive, workers: workers) : Array(0...all.count)
        let budget = AsyncOrderedByteBudget(capacity: options.decoderMemory)
        defer { options.probe?.held(budget.largestHeld) }
        // A claim and a ticket per batch of consecutive streams (one stream, unless they're small).
        let results = await forEachClaimed(batches.count - 1, workers: workers) {
            Worker(reader: DataReader(
                archive: archive, maximumDictionarySize: options.maximumDictionarySize, probe: options.probe, packedChecks: packedChecks,
                readsWhole: true
            ))
        } onCancel: {
            budget.close()
        } _: { @concurrent batch, worker in
            let streams = batches[batch]..<batches[batch + 1]
            // The batch's streams run one after another on this worker's decoder: the largest one's memory covers them.
            // (A stored file's stream needs no window. A batch is one decoder's: `batches` cuts where it changes.)
            var window = 0
            // The largest model the batch's shares pay for (each stream's first block's, peeked): its decoder's limit.
            var model = 0
            for stream in streams {
                let files = all.files(stream)
                guard archive.isInStream(files.first!) else { continue }
                window = max(window, ExtractionLayout.window(archive, files: files))
                if options.budgetsPeekedModel { model = max(model, archive.ppmdModel(files.first!)) }
            }
            let rar4 = archive.catalog.data(all.files(streams.lowerBound).first!).rar4Version != nil
            if rar4 { worker.reader.limitPPMd(to: model) }
            // After cancellation nothing more is checked, but every ticket is still used: a later batch's worker may
            // be waiting for its turn.
            if window == 0 || worker.cancelled {
                budget.pass(batch)
                if worker.cancelled { return }
            } else if window <= worker.held, rar4 == worker.heldRAR4 {
                // The memory the worker holds covers this batch: kept, and the batch's own ticket passed. (Holding it
                // while an earlier batch waits for room only delays that batch: verifying waits for nothing else, and
                // the worker gives it back once a batch doesn't fit or it runs out of batches.)
                budget.pass(batch)
            } else {
                worker.giveBack(to: budget)
                guard await budget.acquire(batch, bytes: window) else {
                    worker.cancelled = true
                    return
                }
                worker.held = window
                worker.heldRAR4 = rar4
            }
            for stream in streams {
                guard let found = verify(StreamFiles(archive, of: all.files(stream)), archive: archive, reader: &worker.reader, buffer: worker.buffer, options: options) else {
                    worker.cancelled = true
                    break
                }
                // A model larger than the share paid for (a later block's): the stream again, alone, after the rest.
                if rar4, worker.reader.ppmdLimit < DataReader.maximumPPMdModel, found.contains(where: \.error.isLimitExceeded) {
                    worker.retry.append(stream)
                    continue
                }
                worker.failures += found
            }
            // Only memory that would be freed is worth holding: a small window stays with the reader anyway, and its
            // bytes go back at once (held across batches, they cost howfar's verification half again in cycles).
            if worker.held - ExtractionLayout.decoderOverhead <= StreamWorkers.keptWindow { worker.giveBack(to: budget) }
        } finish: { (worker: consuming Worker) in
            worker.giveBack(to: budget)
            return worker.cancelled ? nil : (failures: worker.failures, retry: worker.retry)
        }
        var collected: [RarExtractionFailure] = []
        var retry: [Int] = []
        for result in results {
            // A worker that saw cancellation: the list would be partial.
            guard let result else { throw .cancelled }
            collected += result.failures
            retry += result.retry
        }
        // Streams whose PPMd model outgrew their share, one at a time with the decoder's whole limit: each takes a
        // share for its window and that limit from the budget, now idle (later tickets than every batch's), so
        // `decoderMemory` holds (a share larger than all of it runs alone, as any does).
        if !retry.isEmpty {
            var reader = DataReader(archive: archive, maximumDictionarySize: options.maximumDictionarySize, probe: options.probe, packedChecks: packedChecks)
            let buffer = RawStorage(byteCount: 1 << 18)
            for (offset, stream) in retry.sorted().enumerated() {
                let files = all.files(stream)
                let share = ExtractionLayout.window(archive, files: files) - archive.ppmdModel(files.first!) + DataReader.maximumPPMdModel
                guard await budget.acquire(batches.count - 1 + offset, bytes: share) else { throw .cancelled }
                defer { budget.release(share) }
                guard let found = verify(StreamFiles(archive, of: files), archive: archive, reader: &reader, buffer: buffer, options: options) else { throw .cancelled }
                collected += found
                reader.releaseMemory()
            }
        }
        return collected
    }

    /// Where each batch of consecutive streams starts (and, last, the end): a stream per batch, except that small
    /// streams are claimed together, up to about `1/16` of a worker's share of the packed bytes (64 KiB to 4 MiB) or 256
    /// streams, so that a claim and its budget ticket aren't paid per small file (howfar's 29,210 streams: 25,000 lock
    /// waits and wakes among 24 workers). A batch is one decoder's (RAR 1.5–4.x or RAR5).
    static func batches(_ all: StreamGroups, archive: ArchiveStorage, workers: Int) -> [Int] {
        let catalog = archive.catalog
        var total = 0
        for stream in 0..<all.count {
            for index in all.files(stream) {
                total = total &+ catalog.data(index).packedSize
            }
        }
        // Saturated: `workers` is the caller's.
        let (shares, overflow) = max(workers, 1).multipliedReportingOverflow(by: 16)
        let target = min(max(total / (overflow ? .max : shares), 64 << 10), 4 << 20)
        var starts: [Int] = []
        starts.reserveCapacity(min(all.count, total / target + all.count / 256 + 2))
        var bytes = 0, count = 0
        var rar4 = false
        for stream in 0..<all.count {
            let files = all.files(stream)
            var packed = 0
            for index in files {
                packed = packed &+ catalog.data(index).packedSize
            }
            let streamRAR4 = catalog.data(files.first!).rar4Version != nil
            if count == 0 || bytes + packed > target || count == 256 || streamRAR4 != rar4 {
                starts.append(stream)
                bytes = 0
                count = 0
                rar4 = streamRAR4
            }
            bytes += packed
            count += 1
        }
        starts.append(all.count)
        return starts
    }

    /// One stream: its files' failures, or `nil` if the task was cancelled (checked once per buffer).
    private static func verify(
        _ files: StreamFiles, archive: ArchiveStorage, reader: inout DataReader, buffer: RawStorage, options: RarExtractionOptions
    ) -> [RarExtractionFailure]? {
        // The catalog read in place (a local copy retains the arrays every worker shares: `DataReader.start`).
        var failures: [RarExtractionFailure] = []
        func fail(_ index: Int, _ error: RarError) {
            let entry = archive.catalog.entry(index)
            failures.append(RarExtractionFailure(entry: entry, path: FilePath(entry.path), error: archive.blamingPassword(error.named(entry.path), index: index)))
        }
        let alone = files.isOneFile
        for index in files {
            do throws(RarError) {
                if let error = ExtractionLayout.failure(archive, index, options: options, alone: alone) { throw error }
                try reader.start(index, continuing: index != files.first)
                var checksum = archive.checksum(index)
                defer { checksum.wipe() }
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
                archive.checked(index)
            } catch {
                fail(index, error)
                // A checksum mismatch leaves the stream's window right; anything else ends the stream.
                switch error {
                case .crcMismatch, .hashMismatch: continue
                default: break
                }
                if !archive.catalog.data(index).isStored {
                    let following = archive.failure(after: index, error)
                    for later in files where later > index {
                        fail(later, following)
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

package extension RarError {
    /// A decoder's `limitExceeded`: a stream needing more memory than its decoder was allowed.
    var isLimitExceeded: Bool {
        if case .decoding(.limitExceeded, _) = self { true } else { false }
    }
}
