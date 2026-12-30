internal import Bytes
public import BytesAsync
import Disk
import Foundation

/// Something that happened while planning an extraction, for progress reporting. Events arrive in archive
/// order, as each archive is planned, before its files are written.
public enum ZipExtractionEvent {
    /// A directory is being created.
    case creatingDirectory(ZipEntry, path: FilePath)
    /// A file will be decompressed and written. Files are written in parallel after planning, so this
    /// precedes the write, not its completion.
    case extracting(ZipEntry, path: FilePath)
    /// A symbolic link will be created, pointing at `destination`.
    case linking(ZipEntry, path: FilePath, destination: String)
    /// An existing item (or an earlier entry with the same path) was kept, so the entry isn't extracted.
    case skipped(ZipEntry, path: FilePath)
    /// The entry's name was absolute or had `..` components, which were removed: it's extracted to `path`.
    case pathAdjusted(ZipEntry, path: FilePath)
}

/// What to do when an item already exists at an entry's destination: on disk, or planned by an earlier entry (an
/// archive can hold one name twice, or two names the volume treats as one) when the extraction's `duplicates`
/// (``ZipExtractionOptions/disk``) is `.keepLast` (the other policies decide an earlier entry's item themselves).
public enum OverwritePolicy: Sendable, Hashable {
    /// Replace existing items without asking. (An existing directory is never removed to make room for a file.)
    case always
    /// Keep existing items and skip their entries.
    case never
    /// Ask per item: ``ZipExtractionObserver/shouldOverwrite`` (kept, if there's none).
    case ask
}

/// What planning tells its caller, and asks it: the events of each entry planned, and whether to replace an item that's
/// there (``OverwritePolicy/ask``). Called serially, in archive order, on the planning task (the caller's), so the
/// closures may capture and change the caller's state; apart from the options, which are `Sendable` values.
public struct ZipExtractionObserver {
    /// Each entry's event, for progress reporting.
    public var onEvent: ((ZipExtractionEvent) -> Void)?
    /// With ``OverwritePolicy/ask``: `true` to replace the item at `path` (relative to the destination) with `entry`:
    /// one on disk, or (with `duplicates` `.keepLast`) one an earlier entry planned, asked about before it's written.
    public var shouldOverwrite: ((_ entry: ZipEntry, _ path: FilePath) -> Bool)?

    public init(onEvent: ((ZipExtractionEvent) -> Void)? = nil, shouldOverwrite: ((_ entry: ZipEntry, _ path: FilePath) -> Bool)? = nil) {
        self.onEvent = onEvent
        self.shouldOverwrite = shouldOverwrite
    }
}

/// Which entries to extract, given what's on disk: Info-ZIP's freshen (`-f`) and update (`-u`). An earlier entry's item
/// counts as being there, with that entry's time (as `unzip -u` sees it once written).
public enum UpdateMode: Sendable {
    /// Every entry.
    case all
    /// Only entries whose file exists and is older than the entry.
    case freshen
    /// Entries whose file is missing, or exists and is older than the entry.
    case update
}

/// Settings for one archive's extraction: ``ZipArchive/extract(_:to:options:observer:)`` and
/// ``ZipExtractor/add(_:entries:into:options:observer:)``.
public struct ZipExtractionOptions: Sendable {
    /// Creates options with the defaults below, for a machine with `resources` (this one, unless said).
    public init(resources: SystemResources = .current) {
        self.resources = resources
        disk = ExtractionSettings(resources: resources)
    }

    /// Flatten the archive: write every file into the destination root and skip directory entries.
    public var junkPaths = false
    /// Apply the archive's modification dates to extracted files and symbolic links' targets.
    public var restoresTimestamps = true
    /// Apply the archive's modification dates to directories.
    public var restoresDirectoryTimestamps = true
    /// Restore the recorded Unix owner and group (as root; otherwise ignored, as Info-ZIP's failures are).
    public var restoresOwnership = false
    /// Keep setuid, setgid, and sticky bits. Info-ZIP clears them unless asked (`-K`).
    public var keepsSpecialBits = false
    /// Lowercase names: none, those from MS-DOS hosts written in uppercase only (Info-ZIP's `-L`), or all (`-LL`).
    public var lowercaseNames = LowercaseNames.none
    /// What to do when an item already exists. The default is ``OverwritePolicy/always``.
    public var overwrite = OverwritePolicy.always
    /// Which entries to extract given what's on disk.
    public var update = UpdateMode.all
    /// The password for encrypted entries.
    public var password: String?
    /// Disk's settings for the extraction (`ExtractionSettings`, with Disk's defaults), for
    /// ``ZipArchive/extract(_:to:options:observer:)`` and ``ZipArchive/extract(_:into:options:observer:)``. (Several
    /// archives in one ``ZipExtractor`` share one extraction: its settings are given to
    /// ``ZipExtractor/extract(into:disk:_:)-(FilePath,_,_)``, and ``ZipExtractor/add(_:entries:into:options:observer:)``
    /// leaves this alone.)
    ///
    /// - `writers`: the most files written at once, each writer decoding its own. Default: one per performance core.
    ///   No more writers than the archive has files (an idle writer still costs its task).
    /// - `fileSystemWidth`: file system calls at once, at most `writers`.
    /// - `stopsOnFirstFailure`: whether the first failure stops the extraction and is thrown (the default), or
    ///   failures are collected (``ZipExtractionSummary/failures``) while the rest is extracted.
    /// - `progress`: where entries and bytes are counted as they're written, for a client to poll (a timer reading
    ///   `read()`; nothing is published). Its totals are set from the central directory before anything is written.
    /// - `duplicates`: what to do with an entry that's the same item as an earlier one on the destination's volume
    ///   (one name twice, or names it folds together: case, NFC and NFD).
    ///   - `.keepLast` (the default, with ``overwrite`` `.always`: `unzip -o`): the later entry replaces the earlier,
    ///     in archive order. ``overwrite`` and ``update`` decide first, as for an item on disk: `.never` (`unzip -n`)
    ///     skips the later entry, `.ask` asks (`unzip` without `-o` asks too; with no answer it keeps the first and
    ///     fails at the end), freshen and update compare with the earlier entry's time.
    ///   - `.keepFirst`: the later entry is dropped silently, counted in the report's `duplicatesDropped` (Archive
    ///     Utility).
    ///   - `.fail`: the later entry fails without stopping the extraction; with `stopsOnFirstFailure` the extraction
    ///     throws it at the end.
    /// - `collectsTimings`: time per kind of work, in the report.
    ///
    /// (The `com.apple.quarantine` attribute everything extracted gets is the destination's: Disk's
    /// `DestinationOptions.quarantine`, for ``ZipArchive/extract(_:into:options:observer:)``.)
    public var disk: ExtractionSettings
    /// The machine that large entries' decoders are chosen for.
    public var resources: SystemResources
    /// The most tasks that decode one large entry (`nil`: as many as keep busy on ``resources``, by its share of what's left to decode).
    ///
    /// Entries are decoded beside each other, one by each of `disk`'s writers; one of 4 MB and more is split when that leaves cores idle.
    public var decoders: Int?
    /// Merge AppleDouble entries into the items they describe instead of extracting them as files: `._NAME` beside
    /// `NAME`, or `__MACOSX/…/._NAME` (what `ditto -c -k` and the Finder's Compress write for extended attributes, Finder
    /// info, resource forks, and ACLs). On by default, as Archive Utility, `ditto -x -k`, and macOS's `unzip` do. An
    /// entry is merged only if it parses as AppleDouble and the archive holds its file, directory, or symbolic link;
    /// anything else named that way is extracted as the file it is. Every attribute the archive holds is restored,
    /// `com.apple.provenance` included (as `ditto -x` and `aa extract` restore it), and a link's go on the link itself
    /// (`ditto -x` drops them; Disk's `Planner` sets them without following it). Directory entries under `__MACOSX` aren't made (files extracted
    /// there make their parents). Off with ``junkPaths``.
    public var mergesAppleDouble = true
    /// Apply the archive's modification dates to symbolic links themselves, as Archive Utility does (Info-ZIP's `unzip`
    /// leaves a link the time it was made: the default).
    public var restoresLinkTimestamps = false
    /// Write names in the file system's decomposed form (`fileSystemRepresentation`: `Ü` as `U` and a combining
    /// diaeresis), as Archive Utility does, instead of the archive's own bytes (the default, as Info-ZIP's `unzip`).
    /// APFS finds a file by either form but keeps the bytes it was made with, which is what a listing returns.
    public var decomposesNames = false
    /// What the models of PPMd entries decoded at once may take (for tests: `nil` is ``resources``' `dictionaryMemory`, once for all of an extraction's archives).
    package var modelBudget: AsyncByteBudget?
    /// Called by a writer before it writes one of this archive's files, with the entry's index in the selection (for
    /// tests: delaying one entry forces an order on writers that would otherwise race).
    package var beforeWrite: (@Sendable (_ entry: Int) async -> Void)?
    /// Called when several tasks begin to decode an entry, with its size (for tests: nothing else shows it).
    package var onSplit: (@Sendable (_ size: UInt64) -> Void)?

    public enum LowercaseNames: Sendable {
        case none, fromUppercaseHosts, all
    }
}

/// What an extraction did: every failure, with its archive and entry, in plan order, and Disk's report. Its
/// `duplicatesDropped` counts entries dropped or replaced as duplicates (`duplicates` in ``ZipExtractionOptions/disk``; not
/// entries skipped by ``OverwritePolicy`` or ``UpdateMode``), and its `topLevelNames` the entries' first components
/// as planned: decomposed with ``ZipExtractionOptions/decomposesNames``, as Archive Utility counts a zip's.
public typealias ZipExtractionSummary = ExtractionSummary<ZipExtractionFailure, ZipError>

/// An entry that failed to extract or verify, and why.
public struct ZipExtractionFailure: Error, Sendable, CustomStringConvertible {
    /// The archive the entry is in.
    public let archive: FilePath
    public let entry: ZipEntry
    /// Where it was to be written, relative to its archive's destination.
    public let path: FilePath
    /// The error: the archive's data, or Disk's error from writing it (``ZipError/disk(_:)``).
    public let error: ZipError

    public var description: String { "\(path): \(error)" }
}

public extension ZipArchive {
    /// Extracts `entries` (all of them by default) beneath `destination`.
    ///
    /// A ``ZipExtractor`` with one archive, on `options.disk`: see it for how the work is planned and written. The
    /// first failure is thrown (files extracted before it stay; a file that failed is removed), unless
    /// `options.disk.stopsOnFirstFailure` is off: then failures are collected in the summary.
    ///
    /// - Parameters:
    ///   - entries: The entries to extract; all of the archive's by default.
    ///   - destination: The directory to extract into, created if needed. A relative path is resolved
    ///     against the current directory.
    ///   - options: Path handling, timestamps, overwrite policy, password, and Disk's settings (writers, progress,
    ///     duplicates, stopping).
    /// - Throws: The errors of ``ZipArchive/contents(of:using:password:_:)-77zt7`` for damaged entries; ``ZipError/disk(_:)`` for file
    ///   system failures; ``ZipError/cancelled`` if the task is cancelled.
    @concurrent @discardableResult
    func extract(
        _ entries: [ZipEntry]? = nil, to destination: FilePath, options: ZipExtractionOptions = .init(), observer: ZipExtractionObserver = .init()
    ) async throws(ZipError) -> ZipExtractionSummary {
        var options = options
        options.disk.writers = writers(for: entries, options.disk)
        options.disk.expectedWork = options.disk.expectedWork ?? ZipExtractor.expectedWork(entries ?? self.entries, options: options)
        return try await ZipExtractor.extract(into: destination, disk: options.disk) { [options] extractor async throws(ZipError) in
            try await extractor.add(self, entries: entries, options: options, observer: observer)
        }
    }

    /// Extracts `entries` (all of them by default) into `destination`, a directory the caller opened (a staging
    /// directory an app publishes when it's done): as ``extract(_:to:options:observer:)``, with NativeZip's policies on a
    /// duplicate of the destination's descriptor (`Destination.reopened(with:)`), so nothing is looked up by path.
    /// Everything extracted gets the destination's quarantine (its options'); the directory itself is left as it is.
    @concurrent @discardableResult
    func extract(
        _ entries: [ZipEntry]? = nil, into destination: Destination, options: ZipExtractionOptions = .init(),
        observer: ZipExtractionObserver = .init()
    ) async throws(ZipError) -> ZipExtractionSummary {
        var options = options
        options.disk.writers = writers(for: entries, options.disk)
        options.disk.expectedWork = options.disk.expectedWork ?? ZipExtractor.expectedWork(entries ?? self.entries, options: options)
        return try await ZipExtractor.extract(into: destination, disk: options.disk) { [options] extractor async throws(ZipError) in
            try await extractor.add(self, entries: entries, options: options, observer: observer)
        }
    }

    /// The writers for one archive: `disk.writers`, but no more than files (at least 1), since an idle writer still
    /// costs its task (about 6 mallocs and 1 system call each, and 1 M instructions for 23 of them: RESULTS.md,
    /// 2026-11-20 follow-ups).
    private func writers(for entries: [ZipEntry]?, _ disk: ExtractionSettings) -> Int {
        max(1, min(disk.writers, (entries ?? self.entries).count { $0.kind == .file }))
    }
}

/// Extracts any number of archives into one destination with one pool of writers, writing files while it's still
/// planning.
///
/// ``extract(into:disk:_:)-(FilePath,_,_)`` opens the destination and starts Disk's writers (`Extraction`), then calls
/// its closure, which adds archives with ``add(_:entries:into:options:observer:)``. Adding plans
/// an archive serially, in archive order: it sanitizes paths, applies the overwrite and update policies (asking, if the
/// policy asks), reports events, and leaves entries that land on the same item to Disk's duplicate policy (the later
/// replaces the earlier in archive order, is dropped, or fails: the extraction's `duplicates`). Each file is queued for
/// the writers as soon as it's planned; directories are made at once; symbolic links are planned in archive order and
/// made after every file (so no entry is written through a link from an archive), then directories' permissions and
/// timestamps, deepest first.
///
/// Paths are made safe as Info-ZIP does: a leading `/` and any `..` components are removed (reported as
/// ``ZipExtractionEvent/pathAdjusted(_:path:)``). Disk then makes every entry relative to the destination's descriptor,
/// refusing symbolic links anywhere in a path (`O_NOFOLLOW_ANY`) and anything outside it (`O_RESOLVE_BENEATH`). A file
/// that fails to extract is removed.
///
/// Parallelism (Disk's): writers decode their files (CPU work) outside a small limit of writers in file system calls at
/// once, since creating files contends inside APFS. A large compressed entry decodes in a child task while its writer
/// writes, and a large stored one is checksummed and written in 8 MiB pieces.
public struct ZipExtractor: ~Copyable {
    private var planner: Planner<ZipContentSource>
    private let destination: Destination
    private let source: ZipContentSource
    private let record: PlanRecord
    private let stopOnFirstError: Bool
    private let progress: ExtractionProgress?
    /// The extraction's duplicate policy (Disk's): under `.keepLast`, an entry at an earlier entry's item goes through
    /// the overwrite and update policies first.
    private let duplicates: DuplicatePolicy
    /// The process's umask, for entries without a mode (0644 and 0755 less it, as `open` and `mkdir` would leave).
    private let umask: mode_t
    /// Decodes symbolic links' destinations during planning.
    private var linkDecoder: ZipDecoder?
    /// Symbolic links' destinations, decoded during planning: one buffer for all of them.
    private var linkTarget: [UInt8] = []
    /// The entry's path in the destination, built here: the archive's subdirectory and `/`, then the cleaned name.
    private var path = [UInt8](repeating: 0, count: Int(PATH_MAX) * 2)
    /// The observer of the archive being planned (``add(_:entries:into:options:observer:)``'s).
    private var observer = ZipExtractionObserver()

    fileprivate init(
        planner: consuming Planner<ZipContentSource>, destination: Destination, source: ZipContentSource, record: PlanRecord,
        stopOnFirstError: Bool, progress: ExtractionProgress?, duplicates: DuplicatePolicy
    ) {
        self.planner = planner
        self.destination = destination
        self.source = source
        self.record = record
        self.stopOnFirstError = stopOnFirstError
        self.progress = progress
        self.duplicates = duplicates
        umask = Umask.current
    }

    /// Ends planning: the planner goes back to the extraction.
    fileprivate consuming func finish() -> Planner<ZipContentSource> {
        planner
    }

    /// Disk's settings with failures collected rather than thrown (`stopsOnFirstFailure` off): the extractor's default,
    /// which `unzip` relies on (one entry's failure doesn't stop the others). Start from it to change one setting.
    public static var defaultSettings: ExtractionSettings {
        var settings = ExtractionSettings()
        settings.stopsOnFirstFailure = false
        return settings
    }

    /// Extracts the archives `plan` adds into `destination`.
    ///
    /// - Parameters:
    ///   - destination: The directory to extract into, created if needed. A relative path is resolved against the
    ///     current directory. Nothing extracted gets a quarantine: for one, open a `Destination` with it and use the
    ///     `Destination` form.
    ///   - disk: Disk's settings for the whole extraction, every archive added (``defaultSettings`` by default:
    ///     failures collected). `writers`: the most files written at once (each writer decoding its own);
    ///     `fileSystemWidth`: file system calls at once, at most `writers`; `stopsOnFirstFailure`: whether the first
    ///     failure stops everything and is thrown, or failures are collected and returned while everything else is
    ///     extracted; `progress`: where entries and bytes are counted as they're written, for a client to poll (each
    ///     ``add(_:entries:into:options:observer:)`` adds its archive's entries and uncompressed bytes to the totals,
    ///     from the central directory, before planning them; entries it skips are taken off again); `duplicates`: what
    ///     to do with an entry that's the same item as an earlier one, in any archive added
    ///     (``ZipExtractionOptions/disk`` describes the policies).
    ///   - plan: Adds archives with ``add(_:entries:into:options:observer:)``. It runs while files are written.
    /// - Returns: Every failure, in plan order (empty if everything was extracted).
    /// - Throws: Whatever `plan` throws; with `stopsOnFirstFailure`, the first failure's error; ``ZipError/cancelled``
    ///   if the task is cancelled; ``ZipError/disk(_:)`` if `destination` can't be made or opened, or a directory,
    ///   link, or the metadata after the writers fails.
    @concurrent
    public static func extract(
        into destination: FilePath,
        disk: ExtractionSettings = defaultSettings,
        _ plan: (inout ZipExtractor) async throws(ZipError) -> Void
    ) async throws(ZipError) -> ZipExtractionSummary {
        let target = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
            try Destination(destination.absolute, options: destinationOptions(quarantine: nil))
        }
        return try await extract(target, disk: disk, plan)
    }

    /// Extracts the archives `plan` adds into `destination`, a directory the caller opened (a staging directory an app
    /// publishes when it's done), with NativeZip's policies on a duplicate of its descriptor (`Destination.reopened(with:)`):
    /// nothing is looked up by path.
    ///
    /// Everything extracted, every archive's entries, gets the destination's quarantine (its options'): Disk's writers
    /// set it on each file while it's open, and the passes after them on directories (the ones the archives don't
    /// list too) and links: one more call per entry (Disk/RESULTS.md: 13–17% on small files). The destination directory
    /// itself is left as its caller opened it.
    ///
    /// The other parameters, the result, and the errors are as for the `FilePath` form.
    @concurrent
    public static func extract(
        into destination: Destination,
        disk: ExtractionSettings = defaultSettings,
        _ plan: (inout ZipExtractor) async throws(ZipError) -> Void
    ) async throws(ZipError) -> ZipExtractionSummary {
        let target = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
            try destination.reopened(with: destinationOptions(quarantine: destination.options.quarantine))
        }
        return try await extract(target, disk: disk, plan)
    }

    /// NativeZip's policies for a destination, with `quarantine` on everything extracted.
    private static func destinationOptions(quarantine: Quarantine?) -> DestinationOptions {
        var options = DestinationOptions()
        // Planning applies the overwrite policy (an existing item it keeps isn't queued): what's left replaces.
        options.existingItems = .replace
        // Archived modes as they are, as Info-ZIP restores them (planning strips setuid, setgid, and sticky unless
        // asked, and gives entries without a mode the umask's).
        options.permissions = .exact
        options.keepsSpecialBits = true
        // Owners are in the metadata only when asked; Disk sets them only as root.
        options.restoresOwnership = true
        // What's extracted gets it; the destination itself doesn't (the caller's directory).
        options.quarantine = quarantine
        return options
    }

    /// The extraction into `target`, opened with ``destinationOptions(quarantine:)`` and closed here when Disk's extraction
    /// returns. `@concurrent`, as its callers are: the
    /// planning closure stays in their task's region, so Disk's extraction can take it.
    @concurrent
    private static func extract(
        _ target: Destination, disk: ExtractionSettings, _ plan: (inout ZipExtractor) async throws(ZipError) -> Void
    ) async throws(ZipError) -> ZipExtractionSummary {
        // Disk's defaults otherwise: writers make their scratch on their first job, and large-file slots on first use
        // (none here: files are written whole or streamed), so a small archive costs no more than it uses. No more
        // writers than the expected work fills (one archive's callers have already capped them at its files: a file
        // isn't split between writers), and no more file system lanes than writers.
        let settings = disk.scheduled(for: nil)
        let stopsOnFirstFailure = settings.stopsOnFirstFailure
        let progress = settings.progress
        let duplicates = settings.duplicates
        let source = ZipContentSource(writers: settings.writers)
        let record = PlanRecord()

        // Closes `target` (opened or reopened for the extraction) on every path: its last use is Disk's last pass.
        let report = try await Extraction.run(into: target, source: source, settings: settings, mappingDisk: ZipError.init) {
            (planner: inout Planner<ZipContentSource>) async throws(ZipError) in
            var extractor = ZipExtractor(
                planner: planner, destination: target, source: source, record: record, stopOnFirstError: stopsOnFirstFailure,
                progress: progress, duplicates: duplicates
            )
            do throws(ZipError) {
                try await plan(&extractor)
            } catch {
                planner = extractor.finish()
                throw error
            }
            planner = extractor.finish()
        }

        // Disk's failures (writing, making directories and links), with the source's own errors for what it failed.
        var failures = record.failures
        for failure in report.failures {
            guard failure.tag >= 0, failure.tag < record.tags.count else { continue }
            let (jobIndex, entryIndex) = record.tags[failure.tag]
            let job = record.jobs[Int(jobIndex)]
            let error = failure.error.flattened(ZipError.init)
            let relative = failure.path.hasPrefix(job.prefix) ? String(failure.path.dropFirst(job.prefix.count)) : failure.path
            failures.append((failure.tag, ZipExtractionFailure(
                archive: job.archive.path, entry: job.entries[Int(entryIndex)], path: FilePath(relative), error: error
            )))
        }
        return ZipExtractionSummary(failures: failures.sorted { $0.tag < $1.tag }.map(\.failure), report: report)
    }

    /// Plans an archive's extraction: see ``ZipExtractor``. Each file is queued for the writers once planned
    /// (suspending while the queue is full).
    ///
    /// - Parameters:
    ///   - archive: The archive.
    ///   - entries: The entries to extract; all of the archive's by default.
    ///   - subdirectory: Where in the destination the archive goes (a relative path, made if needed); the destination
    ///     itself by default.
    ///   - options: Path handling, timestamps, overwrite and update policies, and password. Its `disk` isn't this
    ///     archive's to choose: Disk's settings are the whole extraction's, given to
    ///     ``extract(into:disk:_:)-(FilePath,_,_)`` (``ZipArchive/extract(_:to:options:observer:)`` passes its options'
    ///     there).
    /// - Returns: The failures planning found (also returned by ``extract(into:disk:_:)-(FilePath,_,_)``): entries
    ///   that can't be read, symbolic links that couldn't be read. (Directories that couldn't be made are among the
    ///   extraction's failures.)
    /// - Throws: With `stopsOnFirstFailure`, the first failure's error; ``ZipError/cancelled`` if the task is cancelled;
    ///   ``ZipError/disk(_:)`` with `DiskError.unsafePath` for a `subdirectory` that isn't a relative path inside the
    ///   destination, and with `DiskError.stopped` once the extraction has stopped on another entry's failure (which
    ///   the extraction throws).
    @discardableResult
    public mutating func add(
        _ archive: ZipArchive, entries: [ZipEntry]? = nil, into subdirectory: FilePath = FilePath(), options: ZipExtractionOptions = .init(),
        observer: ZipExtractionObserver = .init()
    ) async throws(ZipError) -> [ZipExtractionFailure] {
        self.observer = observer
        let selected = entries ?? archive.entries
        let prefix = subdirectory.lexicallyNormalized().string
        let prefixCount = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in try setPrefix(prefix) }
        // What there is to decode, and whether any of it takes the memory of a PPMd model.
        var hasModels = false
        let work = selected.reduce(UInt64(0)) { work, entry in
            if entry.method == ZipArchive.Method.ppmd { hasModels = true }
            return work &+ entry.decodingWork
        }
        let modelBudget = hasModels ? options.modelBudget ?? record.jobs.lazy.compactMap(\.modelBudget).first ?? AsyncByteBudget(capacity: options.resources.dictionaryMemory) : nil
        let job = ArchiveJob(
            archive: archive, entries: selected, password: options.password,
            prefix: prefixCount > 0 ? prefix + "/" : "", resources: options.resources, decoders: options.decoders, modelBudget: modelBudget,
            beforeWrite: options.beforeWrite, onSplit: options.onSplit
        )
        let jobIndex = record.jobs.count
        record.jobs.append(job)
        let failureCount = record.failures.count
        // A tag per entry planned: reserved once, not grown (11–14 reallocations for 2,000 entries).
        record.tags.reserveCapacity(record.tags.count + selected.count)

        // Before a writer asks for its share.
        source.shares.add(work)
        // The totals from the central directory, before anything of this archive is queued.
        progress?.addExpected(Self.expectedWork(selected, options: options))
        // Taken off the totals again at the end (`addExpected` with negative counts).
        var unplanned = ExpectedWork()
        let appleDoubles = options.mergesAppleDouble && !options.junkPaths ? readAppleDoubles(selected, job: job, options: options) : nil

        for (index, entry) in selected.enumerated() {
            if Task.isCancelled { throw .cancelled }
            if options.junkPaths, entry.kind == .directory { continue }
            let tag = record.tags.count
            record.tags.append((Int32(jobIndex), Int32(index)))
            let planned: Bool
            do throws(ZipError) {
                if let appleDoubles, appleDoubles.merged.contains(index) || (entry.kind == .directory && entry.name.withBytes(Self.isSequesterDirectory)) {
                    // Merged into its item (or a `__MACOSX` directory, made only if something is extracted into it).
                    planned = false
                } else {
                    planned = try await plan(
                        entry, index: index, tag: tag, job: job, prefixCount: prefixCount, options: options,
                        appleDouble: appleDoubles?.attachments(of: index)
                    )
                }
            } catch {
                // The extraction is over (cancelled, or stopped by another entry's failure): not this entry's.
                if stopOnFirstError || error.isCancellation || error == .disk(.stopped) { throw error }
                record.failures.append((tag, ZipExtractionFailure(archive: archive.path, entry: entry, path: Self.cleaned(entry.path), error: error)))
                planned = false
            }
            if !planned { source.shares.remove(entry.decodingWork) }
            if !planned, progress != nil { unplanned.addEntry(fileBytes: entry.kind == .file ? entry.uncompressedSize : nil) }
        }
        if unplanned.entries > 0 { progress?.addExpected(entries: -unplanned.entries, bytes: -unplanned.bytes) }
        return record.failures[failureCount...].map(\.failure)
    }

    /// The AppleDouble entries among `selected` that describe another selected entry: which entries they are (not
    /// extracted), and what each described entry gets. `nil` when there are none (the usual archive: one scan of the
    /// names). They're decoded here, during planning, as symbolic links are: small (attributes), except for a
    /// resource fork; one over 64 MB is left as a file.
    private mutating func readAppleDoubles(_ selected: [ZipEntry], job: ArchiveJob, options: ZipExtractionOptions) -> MergedAppleDoubles? {
        // Counted first (the usual archive has none: one scan of the names, nothing allocated), then collected.
        func target(_ entry: ZipEntry) -> (parent: Range<Int>, name: Range<Int>)? {
            guard entry.kind == .file, entry.uncompressedSize >= 26, entry.uncompressedSize <= 64 << 20 else { return nil }
            return entry.name.withBytes(AppleDouble.target(ofBytes:))
        }
        var count = 0
        for entry in selected where target(entry) != nil {
            count += 1
        }
        guard count > 0 else { return nil }
        var candidates: [(index: Int, parent: Range<Int>, name: Range<Int>)] = []
        candidates.reserveCapacity(count)
        for (index, entry) in selected.enumerated() {
            if let (parent, name) = target(entry) { candidates.append((index, parent, name)) }
        }
        // Files, directories, and symbolic links by name (a directory's without its `/`). A link's AppleDouble file holds
        // its own attributes (`ditto -c` writes one for any link that has some, `com.apple.provenance` included): they
        // go on the link, as the archive's other attributes go on their items. By bytes, not canonical equivalence: ditto
        // writes `._NAME` from the item's own name.
        let items = NameTable(selected)
        var result = MergedAppleDoubles()
        result.merged.reserveCapacity(candidates.count)
        result.places.reserveCapacity(candidates.count)
        // One buffer for every AppleDouble file, and one for what it says: `result` copies what it keeps.
        var bytes: [UInt8] = []
        var appleDouble = AppleDouble()
        for (index, parent, name) in candidates {
            let entry = selected[index]
            guard let item = entry.name.withBytes({ items.index(of: $0.extracting(parent), $0.extracting(name), in: selected) }), item != index,
                  ZipArchive.Method.isSupported(entry.method), !entry.isEncrypted || options.password != nil else { continue }
            if linkDecoder == nil { linkDecoder = ZipDecoder() }
            bytes.removeAll(keepingCapacity: true)
            // What the directory claims, up to 64 KiB (AppleDouble files are attributes: kilobytes); a resource fork
            // larger than that grows the array as it's read, never on the size's word alone.
            bytes.reserveCapacity(Int(min(entry.uncompressedSize, 64 << 10)))
            // One that can't be read is planned as a file, where its error is reported. One whose first 4 bytes aren't
            // AppleDouble's magic stops there (the thrown error only ends the decoding): it's a file named `._NAME`.
            guard (try? job.archive.contents(of: entry, using: &linkDecoder!, password: options.password) { chunk throws(ZipError) in
                bytes.append(copying: chunk)
                if bytes.count >= 4, bytes.count - chunk.byteCount < 4, !AppleDouble.hasMagic(bytes.span.bytes) { throw .cancelled }
            }) != nil,
                  appleDouble.read(
                      bytes.span.bytes, skippingQuarantine: destination.options.quarantine != nil, keepsResourceFork: selected[item].kind == .file
                  )
            else { continue }
            result.merged.insert(index)
            if !appleDouble.isEmpty { result.add(appleDouble, to: item) }
        }
        return result.merged.isEmpty ? nil : result
    }

    /// Whether `bytes` are all ASCII.
    private static func isASCII(_ bytes: RawSpan) -> Bool {
        let span = Span<UInt8>(viewing: bytes)
        for index in span.indices where span[index] >= 0x80 {
            return false
        }
        return true
    }

    /// Whether a name is the `__MACOSX` directory or one beneath it (Disk's `AppleDouble.isSequesterDirectory`, by bytes).
    private static func isSequesterDirectory(_ bytes: RawSpan) -> Bool {
        let sequester = ("__MACOSX" as StaticString).bytes
        let count = sequester.byteCount
        guard bytes.byteCount >= count, bytes.extracting(0..<count).bytesEqual(sequester) else { return false }
        return bytes.byteCount == count || Span<UInt8>(viewing: bytes)[count] == UInt8(ascii: "/")
    }

    /// Puts the archive's subdirectory and a `/` at the front of the path buffer: its length.
    private mutating func setPrefix(_ prefix: String) throws(DiskError) -> Int {
        guard !prefix.isEmpty, prefix != "." else { return 0 }
        let bytes = Array(prefix.utf8)
        guard bytes.count < EntryPath.maximumByteCount else { throw .unsafePath(prefix) }
        _ = try EntryPath(validating: bytes.span.bytes)
        if path.count < bytes.count + 1 + Int(PATH_MAX) { path = [UInt8](repeating: 0, count: bytes.count + 1 + Int(PATH_MAX) * 2) }
        for (index, byte) in bytes.enumerated() {
            path[index] = byte
        }
        path[bytes.count] = UInt8(ascii: "/")
        return bytes.count + 1
    }

    /// Plans one entry.
    ///
    /// - Returns: Whether it was planned (`false`: skipped).
    private mutating func plan(
        _ entry: ZipEntry, index: Int, tag: Int, job: ArchiveJob, prefixCount: Int, options: ZipExtractionOptions,
        appleDouble: MergedAppleDoubles.Attachments?
    ) async throws(ZipError) -> Bool {
        // The name, cleaned, after the subdirectory.
        // The name's bytes as stored, unless an option changes them (then a `String`).
        var changed: String?
        switch options.lowercaseNames {
        case .none: break
        case .fromUppercaseHosts:
            if entry.hostSystem == 0 {
                let name = entry.path
                if name.uppercased() == name { changed = name.lowercased() }
            }
        case .all: changed = entry.path.lowercased()
        }
        if options.decomposesNames, !(changed.map { $0.utf8.allSatisfy { $0 < 0x80 } } ?? entry.name.withBytes(Self.isASCII)) {
            // Unsafe: `fileSystemRepresentation` returns a pointer to a C string. Safe: NUL-terminated, valid until the
            // autorelease pool drains (after this statement at the earliest); `String(cString:)` copies it at once.
            changed = unsafe String(cString: ((changed ?? entry.path) as NSString).fileSystemRepresentation)
        }
        let name = changed.map { ZipEntry.Name($0) } ?? entry.name
        let sanitized = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
            try name.withBytes { nameBytes throws(DiskError) in
                if path.count < prefixCount + nameBytes.byteCount { path += [UInt8](repeating: 0, count: prefixCount + nameBytes.byteCount - path.count) }
                return try path.withOutputRawSpan(overwritingFrom: prefixCount) { output throws(DiskError) in
                    try EntryPath.sanitize(nameBytes, into: &output)
                }
            }
        }
        var nameCount = sanitized.count
        if options.junkPaths { nameCount = junkPath(at: prefixCount, count: nameCount) }
        let count = prefixCount + nameCount
        guard nameCount > 0 else {
            observer.onEvent?(.pathAdjusted(entry, path: FilePath()))
            return false
        }
        if sanitized.adjusted { observer.onEvent?(.pathAdjusted(entry, path: relativePath(prefixCount..<count))) }
        let entryPath = try Self.entryPath(path.span.bytes.extracting(0..<count))

        let mask = options.keepsSpecialBits ? UnixMode.permissionsAndSpecial : UnixMode.permissions
        let defaultMode = mode_t(entry.kind == .directory ? 0o755 : 0o644) & ~umask
        var metadata = EntryMetadata(mode: entry.posixPermissions.map { UInt16(truncatingIfNeeded: $0) & mask } ?? UInt16(defaultMode))
        if options.restoresOwnership, let user = entry.ownerID, let group = entry.groupID { metadata.owner = Owner(user: user, group: group) }
        let time = entry.modificationTime
        metadata.times = EntryTimes(modification: time, access: time)

        if entry.kind == .directory {
            observer.onEvent?(.creatingDirectory(entry, path: relativePath(prefixCount..<count)))
            // Applied last, so read-only directories and mtimes aren't disturbed by their contents.
            if !options.restoresDirectoryTimestamps { metadata.times = EntryTimes() }
            try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
                let token = try planner.directory(entryPath, metadata: metadata, attachments: appleDouble != nil, tag: tag)
                if let appleDouble { try Self.attach(appleDouble, to: token, in: &planner) }
            }
            return true
        }

        // Entries that can't be read fail here, before they're reported as being extracted.
        guard ZipArchive.Method.isSupported(entry.method) else { throw .unsupportedMethod(entry.method, entry.path) }
        if case .unsupported = entry.encryption { throw .unsupportedEncryption(entry.path) }
        if entry.isEncrypted, options.password == nil { throw .passwordRequired(entry.path) }

        // What's there, looked up only when a policy needs it: an earlier entry's item (Disk's claims, folded as the
        // volume folds names: decided from the plan, not from whichever writer got there first), else the disk's.
        // Under `.keepFirst` and `.fail` an earlier entry's item is Disk's to decide: the entry goes to it as it is.
        let range = prefixCount..<count
        policies: do {
            guard options.update != .all || options.overwrite != .always else { break policies }
            let earlier = try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in try planner.claim(at: entryPath) }
            var exists = false
            var modification: Timestamp?
            if let earlier {
                guard duplicates == .keepLast else { break policies }
                exists = true
                modification = earlier.modification
            } else if let start = EntryPath.strippedStart(of: entryPath.bytes, components: options.disk.strippedComponents),
                      let item = try? destination.existingItem(at: EntryPath(validating: entryPath.bytes.extracting(droppingFirst: start))) {
                // The item at the entry's path less the components Disk strips (none left: the entry isn't made).
                exists = true
                modification = item.modification
            }
            if options.update != .all {
                if exists {
                    // DOS times have 2-second resolution: an entry within a second of the item isn't newer. An earlier
                    // entry planned without a time is one made now: newer.
                    guard let modification else { return skip(entry, range) }
                    if time <= Timestamp(seconds: modification.seconds.addingSaturating(1), nanoseconds: modification.nanoseconds) {
                        return skip(entry, range)
                    }
                } else if options.update == .freshen {
                    return false
                }
            }
            // An item there: the entry replaces it (Disk's `.replace`, or `.keepLast` for an earlier entry's), or is
            // skipped.
            if exists {
                let replace = switch options.overwrite {
                case .always: true
                case .never: false
                case .ask: observer.shouldOverwrite?(entry, relativePath(range)) ?? false
                }
                guard replace else { return skip(entry, range) }
            }
        }

        if !options.restoresTimestamps { metadata.times = EntryTimes() }
        if entry.kind == .symlink {
            // Read now (links are small), so the event can name the destination. Planned in archive order (a later
            // entry at its item replaces it, or is dropped, as any entry), made after every file.
            if linkDecoder == nil { linkDecoder = ZipDecoder() }
            // Into the extractor's scratch, kept across links (Disk copies the target when the link is planned).
            var target = linkTarget
            linkTarget = []
            defer { linkTarget = target }
            target.removeAll(keepingCapacity: true)
            try job.archive.contents(of: entry, using: &linkDecoder!, password: options.password) { target.append(copying: $0) }
            observer.onEvent?(.linking(entry, path: relativePath(range), destination: String(decoding: target, as: UTF8.self)))
            try rethrowing(as: { ZipError($0) }) { () throws(DiskError) in
                // As Info-ZIP does, only the owner (no mode) on the link; its time when asked (Archive Utility's).
                let token = try planner.symbolicLink(
                    entryPath, target: target.span.bytes,
                    metadata: EntryMetadata(owner: metadata.owner, times: options.restoresLinkTimestamps ? metadata.times : EntryTimes()),
                    attachments: appleDouble != nil, tag: tag
                )
                if let appleDouble { try Self.attach(appleDouble, to: token, in: &planner) }
            }
            return true
        }
        observer.onEvent?(.extracting(entry, path: relativePath(range)))
        let contents = ZipContentSource.Contents(job: job, entry: Int32(index))
        try await rethrowingAsync(as: { ZipError($0) }) { () async throws(DiskError) in
            guard let appleDouble else {
                try await planner.file(entryPath, size: Int(clamping: entry.uncompressedSize), contents: contents, metadata: metadata, tag: tag)
                return
            }
            // Its attributes go with it, for its writer; an ACL is set after the writers.
            let accessControlList = appleDouble.accessControlList
            let token = try await planner.file(
                entryPath, size: Int(clamping: entry.uncompressedSize), contents: contents, metadata: metadata,
                attachments: !accessControlList.isEmpty, extendedAttributes: appleDouble.extendedAttributes, tag: tag
            )
            // (An entry that failed, collected and not thrown, has nothing to add to.)
            if !accessControlList.isEmpty, token != .none { try planner.addAccessControlList(accessControlList.span.bytes, to: token) }
        }
        return true
    }

    /// An entry not extracted because of what's there (``OverwritePolicy``, ``UpdateMode``): its event.
    private func skip(_ entry: ZipEntry, _ range: Range<Int>) -> Bool {
        observer.onEvent?(.skipped(entry, path: relativePath(range)))
        return false
    }

    /// What extracting `entries` writes, from the central directory: Disk's progress totals, and its writer count for a
    /// single archive (`ExtractionSettings.expectedWork`).
    static func expectedWork(_ entries: [ZipEntry], options: ZipExtractionOptions) -> ExpectedWork {
        var expected = ExpectedWork()
        for entry in entries where !(options.junkPaths && entry.kind == .directory) {
            expected.addEntry(fileBytes: entry.kind == .file ? entry.uncompressedSize : nil)
        }
        return expected
    }

    /// `bytes` as an entry's path: Disk's validation, its error as ``ZipError/disk(_:)``.
    @_lifetime(copy bytes)
    private static func entryPath(_ bytes: RawSpan) throws(ZipError) -> EntryPath {
        try rethrowing(as: ZipError.init, from: bytes) { bytes throws(DiskError) in try EntryPath(validating: bytes) }
    }

    /// Gives a planned folder or link its AppleDouble file's attributes and ACL (Disk sets them after the writers).
    private static func attach(_ appleDouble: MergedAppleDoubles.Attachments, to token: EntryToken, in planner: inout Planner<ZipContentSource>) throws(DiskError) {
        // An entry that failed (collected, not thrown) has nothing to add to.
        guard token != .none else { return }
        if !appleDouble.extendedAttributes.isEmpty { try planner.addExtendedAttributes(appleDouble.extendedAttributes, to: token) }
        if !appleDouble.accessControlList.isEmpty { try planner.addAccessControlList(appleDouble.accessControlList.span.bytes, to: token) }
    }

    /// An entry's name as planning cleans it (without the lowercasing or flattening options), for a failure's path.
    static func cleaned(_ name: String) -> FilePath {
        var bytes = [UInt8](repeating: 0, count: name.utf8.count)
        let nameBytes = name.utf8.span.bytes
        let count = (try? bytes.withOutputRawSpan { output throws(DiskError) in try EntryPath.sanitize(nameBytes, into: &output).count }) ?? 0
        return FilePath(String(decoding: bytes[..<count], as: UTF8.self))
    }

    /// Bytes of the path buffer as a path, for events and questions (made only when asked for).
    private func relativePath(_ range: Range<Int>) -> FilePath {
        FilePath(String(decoding: path[range], as: UTF8.self))
    }

    /// Keeps only the last component of the cleaned name at `start` (`count` bytes) for ``ZipExtractionOptions/junkPaths``:
    /// its new length.
    private mutating func junkPath(at start: Int, count: Int) -> Int {
        var slash = start + count - 1
        while slash >= start, path[slash] != UInt8(ascii: "/") {
            slash -= 1
        }
        guard slash >= start else { return count }
        let leaf = start + count - (slash + 1)
        for offset in 0..<leaf {
            path[start + offset] = path[slash + 1 + offset]
        }
        return leaf
    }
}

/// What planning keeps for the end of the extraction: archives, which entry each plan tag is, and failures planning
/// found.
final class PlanRecord {
    var jobs: [ArchiveJob] = []
    /// By plan tag: the archive (its index in `jobs`) and the entry (its index in the job's entries).
    var tags: [(job: Int32, entry: Int32)] = []
    var failures: [(tag: Int, failure: ZipExtractionFailure)] = []
}

/// Entries by name, as AppleDouble merging looks them up: by the name's bytes (a directory's without its `/`), the last
/// entry of a name winning, in one array of slots (open addressing on FNV-1a) instead of a `String` per entry.
struct NameTable {
    /// An entry's index plus 1; 0 for an empty slot.
    private var slots: [Int32]
    private let mask: Int

    init(_ entries: [ZipEntry]) {
        var size = 16
        while size < entries.count * 2 {
            size <<= 1
        }
        slots = [Int32](repeating: 0, count: size)
        mask = size - 1
        for index in entries.indices {
            entries[index].name.withBytes { name in
                let key = Self.key(name, entries[index].kind)
                var slot = Self.hash(RawSpan(), key) & mask
                while slots[slot] != 0 {
                    let other = Int(slots[slot]) - 1
                    if entries[other].name.withBytes({ Self.key($0, entries[other].kind).bytesEqual(key) }) { break }
                    slot = (slot + 1) & mask
                }
                slots[slot] = Int32(truncatingIfNeeded: index + 1)
            }
        }
    }

    /// The index of the entry named `parent/name` (`name` alone for an empty `parent`), if there is one.
    func index(of parent: RawSpan, _ name: RawSpan, in entries: [ZipEntry]) -> Int? {
        var slot = Self.hash(parent, name) & mask
        while slots[slot] != 0 {
            let index = Int(slots[slot]) - 1
            if entries[index].name.withBytes({ Self.matches(Self.key($0, entries[index].kind), parent, name) }) { return index }
            slot = (slot + 1) & mask
        }
        return nil
    }

    /// The bytes an entry is found by: a directory's name without its trailing `/`.
    @_lifetime(copy name)
    private static func key(_ name: RawSpan, _ kind: ZipEntry.Kind) -> RawSpan {
        guard kind == .directory, !name.isEmpty, Span<UInt8>(viewing: name)[name.byteCount - 1] == UInt8(ascii: "/") else { return name }
        return name.extracting(droppingLast: 1)
    }

    /// Whether `key` is `parent/name` (`name` alone for an empty `parent`).
    private static func matches(_ key: RawSpan, _ parent: RawSpan, _ name: RawSpan) -> Bool {
        if parent.isEmpty { return key.bytesEqual(name) }
        let split = parent.byteCount
        return key.byteCount == split + 1 + name.byteCount && Span<UInt8>(viewing: key)[split] == UInt8(ascii: "/")
            && key.extracting(0..<split).bytesEqual(parent) && key.extracting((split + 1)...).bytesEqual(name)
    }

    /// FNV-1a of `parent/name` (`name` alone for an empty `parent`): the same as of the joined bytes.
    private static func hash(_ parent: RawSpan, _ name: RawSpan) -> Int {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        if !parent.isEmpty {
            hash = add(parent, to: hash)
            hash = (hash ^ UInt64(UInt8(ascii: "/"))) &* 0x100_0000_01B3
        }
        return Int(truncatingIfNeeded: add(name, to: hash))
    }

    /// FNV-1a's steps for `bytes`, from `hash`.
    private static func add(_ bytes: RawSpan, to hash: UInt64) -> UInt64 {
        var hash = hash
        let span = Span<UInt8>(viewing: bytes)
        for index in span.indices {
            hash = (hash ^ UInt64(span[index])) &* 0x100_0000_01B3
        }
        return hash
    }
}

/// The AppleDouble files that are merged into other entries, and what each of those gets: everyone's extended attributes in one array, so that thousands of files cost a few allocations.
private struct MergedAppleDoubles {
    /// What one entry gets.
    struct Attachments {
        private let bytes: [UInt8]
        private let range: Range<Int>
        /// An Apple Archive `ACL` blob, or empty.
        let accessControlList: [UInt8]

        /// `XAT` blob's bytes, as the planner takes them, or none.
        var extendedAttributes: RawSpan { bytes.span.bytes.extracting(range) }

        fileprivate init(_ place: Place, in bytes: [UInt8]) {
            (self.bytes, range, accessControlList) = (bytes, place.range, place.accessControlList)
        }
    }

    fileprivate struct Place {
        var range: Range<Int>
        var accessControlList: [UInt8]
    }

    /// The AppleDouble files' entries: not extracted.
    var merged: Set<Int> = []
    /// By the entry they describe.
    fileprivate var places: [Int: Place] = [:]
    private var bytes: [UInt8] = []

    /// Copies what `appleDouble` says of the entry `item`.
    mutating func add(_ appleDouble: AppleDouble, to item: Int) {
        let start = bytes.count
        bytes.append(contentsOf: appleDouble.attributes.bytes)
        places[item] = Place(range: start..<bytes.count, accessControlList: appleDouble.accessControlList)
    }

    func attachments(of item: Int) -> Attachments? { places[item].map { Attachments($0, in: bytes) } }
}
