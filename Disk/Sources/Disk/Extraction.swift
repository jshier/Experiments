import Bytes
public import BytesAsync
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Settings for ``Extraction/run(into:source:settings:_:)``.
public struct ExtractionSettings: Sendable {
    /// Settings with the widths for `resources` (``DiskDefaults``), by default this machine's.
    public init(resources: SystemResources = .current) {
        writers = DiskDefaults.writers(on: resources)
        fileSystemWidth = DiskDefaults.fileSystemWidth(on: resources)
        passWidth = DiskDefaults.passWidth(on: resources)
        waitingBytes = DiskDefaults.waitingBytes(on: resources)
    }

    /// Writer tasks: each takes jobs, compresses (and decodes, in its source's ``ContentSource/write(_:to:)``), then
    /// writes. Default: one per performance core.
    public var writers: Int
    /// What the source holds, when its headers say before the run: ``Extraction/run(into:source:settings:_:)`` starts
    /// no more ``writers`` than it can use (one per entry and per MiB of file bytes), so a small archive doesn't pay
    /// for a writer per core. `nil`: unknown, all of them. A count too low costs only parallelism.
    public var expectedWork: ExpectedWork?
    /// File system calls at once: the extraction's file system lanes, which the writers hand their calls to (each
    /// blocks a dispatch thread in the call). APFS contends beyond a few, so CPU work stays on the writers and the calls
    /// go to the lanes.
    public var fileSystemWidth: Int
    /// Workers in the passes after the writers (file copies, hard links, deferred metadata, refused links' copies,
    /// directories): file system calls with nothing else running, so wider than ``fileSystemWidth``. Independent of
    /// ``fileSystemWidth`` and ``writers``: set it to 1 too for passes that run one item at a time, in order.
    public var passWidth: Int
    /// The container's file system slots the lanes take (``VolumeSlots``): `nil`, the process's pool for the destination's
    /// container, shared with every extraction there.
    public var volumeSlots: VolumeSlots?
    /// Jobs queued ahead of the writers (back-pressure on the planner): with the source's buffers, it bounds memory.
    public var queueCapacity = 16_384
    /// Bytes of queued jobs' paths.
    package var queuePathBytes = 4 << 20
    /// Bytes of small files that may be finished but for their making, waiting for a file system lane, in the form they're stored in
    /// (``PreparedFile``): while the file system is the limit, decoding and compressing go on. Default: a 64th of the memory, 1 GiB at
    /// most (``DiskDefaults/waitingBytes``). However small, there are two blocks of 1 MiB more than writers.
    public var waitingBytes: Int
    /// The largest file a writer gathers from several writes before writing it (bigger ones stream): its staging
    /// buffer's size. Pages past 2 MiB are given back after each use.
    public var stagingCapacity = 1 << 20
    /// Large files (``Planner/beginLargeFile(_:size:metadata:storage:first:minimumPieceSize:attachments:hardLinked:tag:)``) open at once: a
    /// file's slot is held until its last piece is written, which waits behind the queue (NativeAEA: 4 slots left its
    /// walker waiting 6 of 9 seconds; 128 none).
    var largeFileSlots = 128
    /// Stop at the first entry that fails (and throw it), or record failures and go on
    /// (``ExtractionReport/failures``). Cancellation always stops.
    public var stopsOnFirstFailure = true
    /// What to do when two entries are one item on the destination's volume (one path twice, or names the volume
    /// folds together: case, normalization). See ``DuplicatePolicy``.
    public var duplicates = DuplicatePolicy.keepLast
    /// Whether what's extracted gets the times its archive has for it, folders and links included. Without, everything has the time it's
    /// made at, and a plain file costs a system call less: about 5% of the time for an archive of small files (`Disk/RESULTS.md`, 2027-01-01).
    public var restoresTimestamps = true
    /// Leading components every entry's path loses, as `tar --strip-components` drops them: items deep in an archive
    /// re-rooted, as Finder extracts a selection (0, the default, keeps every path; less than 0 is 0). Hard-link and
    /// file-copy targets that name an archive's path lose them too, and so do attachments given by path (an AppleDouble
    /// `._NAME`'s, which follow their item); a symbolic link's target is left as stored. An entry with nothing left (the
    /// folders stripped, the archive's root) is skipped: not made, not counted in the report, not a failure; a file
    /// other names link to is still written, under a hidden name, for its links. ``ExtractionReport/topLevelNames``
    /// counts the paths after stripping.
    public var strippedComponents = 0
    /// Where to count entries and bytes as they're written, for a client to poll.
    public var progress: ExtractionProgress?
    /// Whether the extraction sets the progress's stage (``ExtractionProgress/Stage/extracting``, `.finishing`): off for one of several
    /// extracted as one archive, whose caller sets it.
    public var setsStage = true
    /// Measure time per kind of work (``ExtractionReport/phaseSeconds``, ``ExtractionReport/writerSeconds``).
    public var collectsTimings = false
    /// Tests' observer: called with the job's sequence number when a writer or the planner starts waiting for an
    /// earlier job at the same item (``DuplicatePolicy/keepLast``), after the waiter is registered and before it
    /// suspends, so a test can release the earlier job then. It runs under the job states' lock: it may resume tasks
    /// but must not call back into the extraction. `nil` (the default) costs one check on the waiting path only.
    package var onJobWait: (@Sendable (Int) -> Void)?
    /// Called when a writer waits for memory for its next prepared file (``waitingBytes``), once it's queued: tests wait on it.
    package var onBlockWait: (@Sendable () -> Void)?

    /// The settings as ``Extraction/run(into:source:settings:_:)`` will start them, for a format to size its source
    /// by before building it: `expected` (when given) as ``expectedWork``, ``writers`` at least one and at most one per
    /// expected entry and per MiB of expected bytes (and at most `maximumWriters`), and ``fileSystemWidth`` at least one
    /// and at most the writers.
    ///
    /// - Parameters:
    ///   - expected: The archive's totals, or `nil` to keep ``expectedWork``.
    ///   - maximumWriters: The format's own cap on writers (the buffers its pool holds for them, a file's forks), at
    ///     least one counted.
    /// - Returns: The settings with ``writers`` and ``fileSystemWidth`` clamped.
    public func scheduled(for expected: ExpectedWork?, maximumWriters: Int = .max) -> ExtractionSettings {
        var settings = self
        if let expected { settings.expectedWork = expected }
        settings.writers = min(settings.writers, max(1, maximumWriters))
        settings.writers = Extraction.usefulWriters(settings)
        settings.fileSystemWidth = max(1, min(settings.fileSystemWidth, settings.writers))
        return settings
    }

    /// Whether an entry's `error` ends the extraction, to be thrown rather than recorded with the extraction going on: with
    /// ``stopsOnFirstFailure`` any does; without, a cancellation, or Disk having stopped (`DiskError.stopped`: a failure
    /// elsewhere already ended it).
    @export(implementation)
    public func stops(for error: some DiskFailing) -> Bool {
        stopsOnFirstFailure || error.isCancellation || error == .disk(.stopped)
    }
}

/// What an extraction does with entries that are one item on the destination's volume: one path named twice, or two
/// names the volume treats as one (`Readme.txt` and `README.txt` where case folds, `é` composed and decomposed on every
/// Mac volume). The volume decides: the planner finds candidates under a generous folding and confirms each with the
/// volume itself (the parents' inodes, and the two names created in a private probe directory). Directories merge
/// under every policy.
///
/// A directory never replaces a file, and a file never replaces a directory: the later is dropped (``keepFirst``) or
/// fails (``keepLast``, ``fail``) without stopping the extraction. An entry beneath a path a file or link claims is the
/// directory that path would need.
public enum DuplicatePolicy: Sendable, Hashable {
    /// The first entry stays; later ones are dropped silently (Archive Utility's expansion), their contents and
    /// attachments with them, counted done in the progress and in ``ExtractionReport/duplicatesDropped``. A dropped
    /// file other names link to (planned `hardLinked`) is still written under a hidden name, its links made from there.
    case keepFirst
    /// The later entry replaces the earlier, in archive order (`unzip -o`, `tar`): an earlier file not yet started is
    /// skipped; one under way is waited for, then set aside and removed (only the extraction's own item, whatever
    /// ``DestinationOptions/existingItems`` says); an earlier link or special file isn't made. A later directory, or
    /// entries beneath it, replace an earlier symbolic link. Replaced entries count in
    /// ``ExtractionReport/duplicatesDropped``.
    case keepLast
    /// The later entry fails (``DiskError/exists(_:)``, or ``DiskError/notADirectory(_:)`` for a directory where a file
    /// is) without stopping the extraction, whatever ``ExtractionSettings/stopsOnFirstFailure`` says: the first stays,
    /// the rest is extracted, and then the extraction fails (with ``ExtractionSettings/stopsOnFirstFailure``) or lists
    /// the failure (``ExtractionReport/failures``), as `unzip` without `-o` does.
    case fail
}

/// The archive's top-level names as an extraction planned them, Archive Utility's count for publishing one item
/// unwrapped (``Destination/publishUnwrapped(as:topLevel:)``): each entry's first component (after
/// ``ExtractionSettings/strippedComponents``), exact bytes (no folding),
/// the archive's root entry left out, dropped duplicates included. Only the first name is kept.
public struct TopLevelNames: Sendable, Hashable {
    public init() {}

    /// The first top-level name planned, or `nil` if none was.
    public private(set) var first: [UInt8]?
    /// Whether a top-level name other than ``first`` was planned.
    public private(set) var hasOthers = false

    /// Exactly one top-level name.
    public var isSingle: Bool { first != nil && !hasOthers }

    /// Adds an entry's first component.
    public mutating func add(_ name: RawSpan) {
        guard !hasOthers, name.byteCount > 0 else { return }
        guard let first else {
            first = [UInt8](copying: name)
            return
        }
        if !first.span.bytes.bytesEqual(name) { hasOthers = true }
    }

    /// Adds another extraction's names (several extractions into one folder).
    public mutating func add(_ other: TopLevelNames) {
        if other.hasOthers { hasOthers = true }
        if let name = other.first { add(name.span.bytes) }
    }
}

/// Why an entry failed: Disk's own error, or the source's (``ContentSource/Failure``: decoding, a checksum), each as it
/// was thrown. Composed, not flattened: a client matches its own error type, with nothing boxed.
public enum EntryError<SourceFailure: Error>: Error, CustomStringConvertible {
    /// Writing it: making, writing, or finishing the item.
    case disk(DiskError)
    /// The source of its contents.
    case source(SourceFailure)

    public var description: String {
        switch self {
        case let .disk(error): error.description
        case let .source(error): "\(error)"
        }
    }

    /// Runs Disk calls (`FileOutput.write`) inside a source's ``ContentSource/write(_:to:)``: their errors as ``disk(_:)``.
    @inlinable @inline(__always)
    public static func fromDisk<R>(_ body: () async throws(DiskError) -> R) async throws(EntryError) -> R {
        do throws(DiskError) {
            return try await body()
        } catch {
            throw .disk(error)
        }
    }
}

extension EntryError: Sendable where SourceFailure: Sendable {}
extension EntryError: Equatable where SourceFailure: Equatable {}

/// An entry that failed, with ``ExtractionSettings/stopsOnFirstFailure`` off.
public struct EntryFailure<SourceFailure: Error>: Error, CustomStringConvertible {
    /// The entry's path in the destination.
    public var path: String
    /// The caller's tag for the entry (an index in its archive).
    public var tag: Int
    public var error: EntryError<SourceFailure>

    public init(path: String, tag: Int, error: EntryError<SourceFailure>) {
        self.path = path
        self.tag = tag
        self.error = error
    }

    public var description: String { "\(path): \(error)" }
}

extension EntryFailure: Sendable where SourceFailure: Sendable {}

/// What an extraction did. Generic over the source's failure only for ``failures``.
public struct ExtractionReport<SourceFailure: Error> {
    /// An empty report (what a client's summary starts from).
    public init() {}

    public var directories = 0
    public var files = 0
    public var symbolicLinks = 0
    public var hardLinks = 0
    public var specialFiles = 0
    /// Entries left alone: existing items under ``ExistingItemPolicy/skip``, devices without root.
    public var skipped = 0
    /// Entries that aren't in the result because another entry is the same item (``ExtractionSettings/duplicates``):
    /// later ones dropped (``DuplicatePolicy/keepFirst``), earlier ones replaced (``DuplicatePolicy/keepLast``).
    /// Directories that merge aren't counted. A resource fork in a file's attachments (`com.apple.ResourceFork` in its
    /// extended attributes) whose source wrote the file's fork itself (``FileOutput/writeResourceFork(_:)``) is passed
    /// over and counted here too: the two would overwrite each other's bytes.
    public var duplicatesDropped = 0
    /// The top-level names planned, for ``Destination/publishUnwrapped(as:topLevel:)``.
    public var topLevelNames = TopLevelNames()
    /// Bytes of file contents (before compression): data forks only (``resourceForkBytes``).
    public var fileBytes = 0
    /// Bytes of the resource forks sources wrote (``FileOutput/writeResourceFork(_:)``) for the files counted in
    /// ``files``, a fork the volume refused included (``VolumeShortfalls/filesWithoutResourceForks``). Forks given as
    /// extended attributes aren't counted. The progress counts them with the data (``ExtractionProgress/bytes``).
    public var resourceForkBytes = 0
    /// What the volume couldn't hold, counted for this extraction (``Destination/shortfalls`` after it, less before):
    /// items unquarantined, hard links copied, items not made, flags dropped. An app can say so once.
    public var shortfalls = VolumeShortfalls()
    /// Files stored plain, inline, and in resource forks.
    package var plainFiles = 0
    package var inlineFiles = 0
    package var forkFiles = 0
    /// With ``ExtractionSettings/stopsOnFirstFailure`` off: the entries that failed, in the order they failed.
    public var failures: [EntryFailure<SourceFailure>] = []
    public var seconds = 0.0
    /// Seconds per phase: the planning, then each pass after the writers that ran.
    public var phaseSeconds: [ExtractionPhase: Double] = [:]
    /// Writers' seconds by kind of work, summed over writers (``ExtractionSettings/collectsTimings``).
    public var writerSeconds: [WriterWork: Double] = [:]
    /// Seconds the planner waited for room in the queue.
    public var plannerWaitSeconds = 0.0
    /// Times the planner waited for room in the queue (each one a suspension and a wake-up).
    public var plannerWaits = 0
    /// Writers started (or, after a stop, that would have been): enough for the files queued at once and one to wait for
    /// the next, up to ``ExtractionSettings/writers``. A few more or fewer from run to run.
    package var writersStarted = 0
}

/// A part of an extraction, timed in ``ExtractionReport/phaseSeconds``.
public enum ExtractionPhase: Sendable, Hashable, CaseIterable {
    /// The plan (the caller's walk): directories made, files queued, the rest recorded. The writers run alongside.
    case planning
    /// The passes after the writers, in the order they run: file copies (``Planner/fileCopy(_:ofPath:metadata:tag:)``),
    /// hard links, special files, symbolic links (and hard links to them), deferred metadata, the copies made for hard
    /// links the volume refused, and directories' metadata.
    case fileCopies, hardLinks, specialFiles, symbolicLinks, deferred, refusedLinkCopies, directories
}

/// A kind of writer work, timed in ``ExtractionReport/writerSeconds`` (with ``ExtractionSettings/collectsTimings``).
public enum WriterWork: Int, Sendable, Hashable, CaseIterable {
    /// Waiting: for a job, and for the file system lanes to make the writer's calls.
    case wait
    /// Compressing a file's chunks (on the writer, outside the file system lanes), and producing its bytes from the
    /// source.
    case compress, produce
    /// The file-system calls: `openat`, data `pwrite`s, the resource fork, metadata, `close`.
    case open, data, fork, finish, close
    /// Large files: writing a piece, waiting for its turn at the fork, and finishing the file.
    case piece, turn, largeFileFinish
}

extension ExtractionReport: Sendable where SourceFailure: Sendable {}

/// An extraction's failure, as it was thrown: the disk's, a source's (``ContentSource/Failure``), or the plan's own
/// (its walker's error).
public enum ExtractionError<PlanFailure: Error, SourceFailure: Error>: Error {
    case disk(DiskError)
    case source(SourceFailure)
    case plan(PlanFailure)

    /// An entry's failure (the one that stopped the extraction).
    public init(_ error: EntryError<SourceFailure>) {
        switch error {
        case let .disk(error): self = .disk(error)
        case let .source(error): self = .source(error)
        }
    }
}

extension ExtractionError: Sendable where PlanFailure: Sendable, SourceFailure: Sendable {}
extension ExtractionError: Equatable where PlanFailure: Equatable, SourceFailure: Equatable {}

/// Identifies a planned entry, to add extended attributes or an ACL to it (``Planner/addExtendedAttributes(_:to:)``),
/// or, for a file, to link other names to it (``Planner/hardLink(_:to:tag:)``).
public struct EntryToken: Sendable, Hashable {
    /// The entry's deferred record, or -1.
    let deferred: Int
    /// The entry's path in the planner's arena (files planned `hardLinked`), or -1.
    let path: Int
    /// The file's slot in ``FileIdentities`` (a deferred file planned `hardLinked`), or -1.
    var identity = -1

    /// No entry: nothing can be added to it.
    public static var none: EntryToken { EntryToken(deferred: -1, path: -1) }
}

/// A large file being written in pieces.
public struct LargeFileToken: Sendable {
    /// A streamed file's size until its last piece (``Planner/beginStreamedFile(_:metadata:attachments:hardLinked:tag:)``).
    static let unknownSize = Int.max

    let slot: Int
    let size: Int

    /// Whether the file is written APFS-compressed (its storage asked for it, and its size and pieces allow it). Its
    /// pieces in which no 64 KiB chunk ends then have no job of their own: they're written, and counted in the
    /// progress, with the piece that completes the chunk.
    public let isCompressed: Bool

    /// The file's entry: to add extended attributes or an ACL to it (planned with `attachments`), or to link other
    /// names to it (planned `hardLinked`). ``EntryToken/none`` if it has neither.
    public let entry: EntryToken
}

// MARK: - Running

/// Extracting a tree: a planner on the calling task makes directories and queues files, writers write them, and the
/// passes after them make links and finish metadata. See ``run(into:source:settings:_:)``.
public enum Extraction {
    /// A writer's task, and the writers it starts as jobs come faster than writers wait for them, its child tasks (each
    /// of which may start more). It ends when they have.
    private nonisolated(nonsending) static func writerTask<Source: ContentSource>(_ context: ExtractionContext<Source>) async {
        // `run` goes six calls deep in frames of up to 1 KiB, through the source's own. The writer is in a function of
        // its own, called after this: in the task's closure, its frame outgrew the task's first slab.
        await reserveTaskStack()
        await runWriter(context)
    }

    @inline(never)
    private nonisolated(nonsending) static func runWriter<Source: ContentSource>(_ context: ExtractionContext<Source>) async {
        // The throwing group, though nothing throws: the other boxes each child's closure once more, to make it throwing.
        try? await withThrowingDiscardingTaskGroup { group in
            var writer = Writer(context, index: context.takeWriterIndex())
            await writer.run { group.addTask(operation: context.writerBody!) }
        }
    }

    /// Extracts the tree `plan` describes into `destination`.
    ///
    /// Runs off the caller's actor, every part a child task of the calling task:
    /// - `plan` runs on the calling task: it calls the ``Planner`` for each entry, in archive order. Directories are made
    ///   at once (so a file's parent exists before it's queued); files are queued for the writers (the planner suspends
    ///   while the queue is full); links, special files, and metadata are recorded.
    /// - Up to ``ExtractionSettings/writers`` writers, started as files are queued and no writer waits for one, take files, get their bytes from `source`, compress them, and write them,
    ///   their file system calls made by up to ``ExtractionSettings/fileSystemWidth`` file system lanes (on dispatch
    ///   threads).
    /// - After the writers: hard links, special files, symbolic links (last, so nothing is written through one),
    ///   deferred metadata (extended attributes, ACLs, then mode, times, flags), and directories' metadata.
    ///
    /// Cancelling the task stops every part promptly: writers skip what's queued (releasing its contents), and the
    /// planner's next call throws. A file being written is removed; what was finished stays, and directories made keep
    /// their temporary permissions (owner-writable). With a staging destination, ``Destination/discard()`` removes it
    /// all.
    ///
    /// - Returns: Counts and timings.
    /// - Throws: ``ExtractionError/disk(_:)`` (``DiskError/cancelled`` on cancellation), or ``ExtractionError/plan(_:)``
    ///   with `plan`'s own error.
    @concurrent @discardableResult
    public static func run<Source: ContentSource, PlanFailure: Error>(
        into destination: Destination, source: Source, settings: ExtractionSettings = .init(),
        _ plan: (inout Planner<Source>) async throws(PlanFailure) -> Void
    ) async throws(ExtractionError<PlanFailure, Source.Failure>) -> ExtractionReport<Source.Failure> {
        let started = MonotonicClock.now
        let shortfallsBefore = destination.shortfalls
        if settings.writers > 0, destination.options.directoryResolution == .descriptors { DiskDefaults.raiseDescriptorLimit() }
        // The writers and file-system lanes worth starting (a format sized its source by the same rule).
        let settings = settings.scheduled(for: nil)
        let context = ExtractionContext(destination: destination, source: source, options: settings)
        if settings.setsStage { settings.progress?.setStage(.extracting) }
        var planner = Planner(context)
        var planFailure: PlanFailure?
        let writerBody: ChildTaskBody = { await writerTask(context) }
        context.writerBody = writerBody
        await withTaskCancellationHandler {
            try? await withThrowingDiscardingTaskGroup { group in
                // The first writer, which starts the others.
                group.addTask(operation: writerBody)
                let planStarted = MonotonicClock.now
                do throws(PlanFailure) {
                    try await plan(&planner)
                } catch {
                    // A plan that threw because the extraction stopped (the planner threw its failure) reports that
                    // failure; its own error otherwise.
                    if context.stoppingFailure == nil {
                        planFailure = error
                        context.fail(.disk(.cancelled), path: "", tag: -1, stopping: true)
                    }
                }
                await planner.abandonOpenFile(planReturned: planFailure == nil)
                context.queue.close()
                planner.phases[.planning] = MonotonicClock.seconds(since: planStarted)
            }
            // Every writer is done: the closure, which holds the context, let go. Files deferred and never queued again (the plan didn't, or stopped first): failed,
            // not lost.
            context.writerBody = nil
            for job in context.parked.withLock({ jobs in defer { jobs = [] }; return jobs }) where !context.isStopped {
                context.noteNotMade(job.order)
                context.fail(.disk(.deferred), path: String(decoding: job.path, as: UTF8.self), tag: job.tag)
            }
            // Files they prepared may wait for a lane still: every one is made (or skipped, after a stop) before anything else.
            if context.isStopped { context.lanes.dropFiles() }
            await context.lanes.finishFiles()
            context.lanes.close()
        } onCancel: {
            context.fail(.disk(.cancelled), path: "", tag: -1, stopping: true)
        }
        defer {
            // After a failure: folders made get their quarantine, and directories that were there, lent their owner's permissions, get
            // their own back.
            if !planner.directoriesDone {
                planner.quarantineFoldersLeft()
                planner.restoreLentDirectories()
            }
            planner.closeDirectories()
            // After a failure: the passes that remove it didn't run.
            context.probe.remove(from: destination)
        }
        if let planFailure { throw .plan(planFailure) }
        if let failure = context.stoppingFailure { throw ExtractionError(failure) }
        if settings.setsStage { settings.progress?.setStage(.finishing) }
        do throws(DiskError) {
            try await planner.finish()
        } catch {
            // The passes after the writers stop on Disk's errors only; a source's is recorded by then.
            if let failure = context.stoppingFailure { throw ExtractionError(failure) }
            throw .disk(error)
        }
        // Duplicates refused without stopping, once everything else is extracted.
        if settings.stopsOnFirstFailure, let failure = context.unstoppingFailure { throw ExtractionError(failure) }
        var report = planner.report
        context.counters.add(to: &report)
        report.topLevelNames = planner.topLevel
        report.failures = context.failures.withLock { $0 }
        report.shortfalls = destination.shortfalls - shortfallsBefore
        report.seconds = MonotonicClock.seconds(since: started)
        report.phaseSeconds = planner.phases
        report.writerSeconds = context.timings?.seconds ?? [:]
        report.plannerWaitSeconds = Double(context.queue.pushWaitNanoseconds.load(ordering: .relaxed)) / 1e9
        report.plannerWaits = context.queue.pushWaits.load(ordering: .relaxed)
        report.writersStarted = context.queue.consumersStarted
        return report
    }

    /// The writers worth starting: ``ExtractionSettings/writers``, at most one per expected entry and per MiB of
    /// expected bytes (a large file's pieces keep several busy), at least one. Each writer started costs its task and
    /// state (One file: 32 KB with 24 writers: 233 allocations).
    package static func usefulWriters(_ settings: ExtractionSettings) -> Int {
        let writers = max(1, settings.writers)
        guard let work = settings.expectedWork else { return writers }
        return min(writers, max(1, work.entries.addingSaturating(work.bytes >> 20)))
    }
}

// MARK: - Shared state

/// Counts the writers keep, read once at the end.
final class WriterCounters: Sendable {
    let files = Atomic<Int>(0)
    let bytes = Atomic<Int>(0)
    let plain = Atomic<Int>(0)
    let inline = Atomic<Int>(0)
    let fork = Atomic<Int>(0)
    let skipped = Atomic<Int>(0)
    /// Resource forks the source wrote, for the files counted (``ExtractionReport/resourceForkBytes``).
    let resourceForkBytes = Atomic<Int>(0)
    /// Resource forks in attachments passed over: the file's source wrote its own (``ExtractionReport/duplicatesDropped``).
    let duplicateResourceForks = Atomic<Int>(0)

    func count(_ form: StoredForm, bytes byteCount: Int, resourceFork: Int = 0) {
        switch form {
        case .plain: plain.add(1, ordering: .relaxed)
        case .inline: inline.add(1, ordering: .relaxed)
        case .resourceFork: fork.add(1, ordering: .relaxed)
        case .skipped:
            skipped.add(1, ordering: .relaxed)
            return
        }
        files.add(1, ordering: .relaxed)
        bytes.add(byteCount, ordering: .relaxed)
        if resourceFork > 0 { resourceForkBytes.add(resourceFork, ordering: .relaxed) }
    }

    /// A file counted compressed (`inline`, or in the fork) that the kernel decompressed afterwards (a resource fork
    /// set on it by the deferred pass): counted plain.
    func decompressed(inline wasInline: Bool) {
        if wasInline {
            inline.subtract(1, ordering: .relaxed)
        } else {
            fork.subtract(1, ordering: .relaxed)
        }
        plain.add(1, ordering: .relaxed)
    }

    func add<Failure>(to report: inout ExtractionReport<Failure>) {
        report.files += files.load(ordering: .relaxed)
        report.fileBytes += bytes.load(ordering: .relaxed)
        report.plainFiles += plain.load(ordering: .relaxed)
        report.inlineFiles += inline.load(ordering: .relaxed)
        report.forkFiles += fork.load(ordering: .relaxed)
        report.skipped += skipped.load(ordering: .relaxed)
        report.resourceForkBytes += resourceForkBytes.load(ordering: .relaxed)
        report.duplicatesDropped += duplicateResourceForks.load(ordering: .relaxed)
    }
}

/// Nanoseconds per kind of writer work (with ``ExtractionSettings/collectsTimings``).
final class WorkTimings: Sendable {
    /// One counter per kind, in one allocation.
    private let counters = RelaxedCounters(count: WriterWork.allCases.count)

    @inline(__always)
    func add(_ kind: WriterWork, since start: Int) {
        counters.add(MonotonicClock.nanoseconds(since: start), at: kind.rawValue)
    }

    var seconds: [WriterWork: Double] {
        var result: [WriterWork: Double] = [:]
        for kind in WriterWork.allCases {
            let value = counters.value(at: kind.rawValue)
            if value > 0 { result[kind] = Double(value) / 1e9 }
        }
        return result
    }
}

/// One unit of work for a writer: a whole file, or a piece of a large file.
struct WriteJob<Contents: Sendable>: Sendable {
    enum Kind: Sendable {
        case file, piece
        /// A piece of a sparse file: stored bytes, which its map places (``Planner/beginSparseFile(_:map:nothing:metadata:attachments:hardLinked:tag:)``).
        case sparsePiece
    }

    var kind: Kind
    var contents: Contents
    /// The directory the file is made in (its parent, or the destination), and where its name starts in its path.
    var directory: Int32 = -1
    var leaf = 0
    /// The file's size (-1: unknown, streamed).
    var size = 0
    var metadata = EntryMetadata()
    var storage = Storage.plain
    /// Finish only `UF_COMPRESSED` now; the rest after the writers (extended attributes, an ACL, locking flags).
    var deferred = false
    var tag = 0
    // Pieces:
    var largeFile = -1
    var piece = 0
    var fileOffset = 0
    /// A piece's byte count; a file's resource fork size (``Planner/file(_:size:contents:metadata:storage:attachments:extendedAttributes:hardLinked:resourceForkSize:tag:)``).
    var count = 0
    /// Earlier pieces holding the start of this piece's first chunk, oldest first; the job holds a reference to each.
    var bridge = Bridge<Contents>()
    /// Bytes of the bridge's pieces that had no job of their own (no chunk ends in them): counted in the progress with
    /// this piece's.
    var bridgedBytes = 0
    /// Files under ``DuplicatePolicy/keepLast``: the job's sequence number in ``JobStates`` (-1: none).
    var sequence = -1
    /// An earlier job at the same item, to wait for and set aside before this file is made (-1: none).
    var after = -1
    /// The file's slot in ``FileIdentities`` (a deferred file: the passes reopen it), or -1.
    var identity = -1
    /// The hidden name (``ProbeDirectory``, `hN`) the earlier item is kept under, when other names link to it; -1: it's
    /// removed.
    var hide = -1
    /// Where the earlier item's path (from the destination, the spelling that made it) starts in the job's path bytes,
    /// after this file's own and a NUL; 0: none.
    var asidePath = 0
    /// Extended attributes the file's writer sets, in the context's ``ExtractionContext/attributeBlobs``.
    var attributes = AttributeBlob.none
    /// The file's path in the planner's arena, which only grows: its place in push order (``Planner/requeueDeferred(_:)`` queues
    /// parked files again in it), and its name in ``ExtractionContext/notMade``.
    var order = 0
}

/// A file job its source deferred (``DiskError/deferred``), kept for ``Planner/requeueDeferred(_:)``: the job's fields
/// without its contents (released by its writer) or what it set aside first (done before its source wrote), and its
/// path's bytes copied (the queue's ring and the writer's buffer are reused). Its directory's descriptor stays open
/// until the extraction ends (the planner's table).
struct ParkedJob: Sendable {
    var order: Int
    var sequence: Int
    var directory: Int32
    var leaf: Int
    var size: Int
    var metadata: EntryMetadata
    var storage: Storage
    var deferred: Bool
    var tag: Int
    var identity: Int
    var resourceForkSize: Int
    var attributes: AttributeBlob
    var path: [UInt8]
}

/// Pieces whose bytes begin a chunk that a later piece completes: each piece's contents and where its bytes go.
///
/// The first part is held inline: a bridge is usually one piece (the previous piece's tail, wherever a chunk crosses
/// pieces of at least a chunk: every bridge of NativeAEA's segment-sized pieces), so those cost no allocation, at 72
/// bytes more in each queued job. Only pieces smaller than a chunk make longer bridges, and only those allocate.
struct Bridge<Contents: Sendable>: Sendable {
    typealias Part = (contents: Contents, fileOffset: Int, count: Int)
    /// The most pieces a chunk may span: a 64 KiB chunk over pieces of at least a seventh of it spans 8.
    static var capacity: Int { 8 }
    private var first: Part?
    private var rest: [Part] = []

    var count: Int { first == nil ? 0 : 1 + rest.count }
    var isEmpty: Bool { first == nil }

    mutating func append(_ contents: Contents, fileOffset: Int, count: Int) {
        guard first != nil else {
            first = (contents, fileOffset, count)
            return
        }
        if rest.capacity == 0 { rest.reserveCapacity(Self.capacity - 1) }
        rest.append((contents, fileOffset, count))
    }

    subscript(index: Int) -> Part { index == 0 ? first! : rest[index - 1] }
}

/// What the planner and the writers share.
final class ExtractionContext<Source: ContentSource>: @unchecked Sendable {
    // Unchecked: the large files' fields are set by the planner before it queues their pieces (the queue's lock orders
    // them), and the attribute blobs are the planner's; everything else is immutable, a `Mutex`, or atomics.
    let destination: Destination
    let source: Source
    let options: ExtractionSettings
    let queue: JobQueue<WriteJob<Source.Contents>>
    let counters = WriterCounters()
    /// Writers' seconds by kind (``ExtractionSettings/collectsTimings``; `nil` otherwise).
    let timings: WorkTimings?
    let failures = Mutex<[EntryFailure<Source.Failure>]>([])
    private let stopping = Mutex<EntryError<Source.Failure>?>(nil)
    let stopped = Atomic<Bool>(false)
    /// Large files' slots and their indexes, made by the planner before its first large file
    /// (``makeLargeFileTables()``): an extraction with none makes neither. Set once, before any job names a large file
    /// (the queue's lock orders it before a writer's read).
    private var largeFileTables: (slots: LargeFileTable, free: AsyncIndexPool)?
    /// Every writer's path buffer, then every file system lane's, one allocation (``WriterCore/pathCapacity`` bytes each).
    let writerPaths: RawStorage
    /// Every writer's work, one closure for them all (`ChildTaskBody`), while the writers run: it holds the context, so
    /// `Extraction.run` sets it before the first and clears it after the last.
    var writerBody: ChildTaskBody?
    private let writersRunning = Atomic<Int>(0)

    /// The index of a writer now running: 0 for the first, below ``ExtractionSettings/writers`` (the queue starts no
    /// more).
    func takeWriterIndex() -> Int { writersRunning.add(1, ordering: .relaxed).oldValue }

    /// The jobs' states, under ``DuplicatePolicy/keepLast`` (`nil` otherwise).
    let jobStates: JobStates?
    /// The private directory where names are probed and replaced or hidden items kept, made on the first need.
    let probe = ProbeDirectory()
    /// What the passes after the writers check before applying metadata by path.
    let identities = FileIdentities()
    /// The extended attributes writers set. The planner's alone to add to; the jobs name its bytes, which stay until the
    /// context goes (every writer holds it).
    var attributeBlobs = AttributeBlobs()
    /// What makes the writers' file system calls (up to ``ExtractionSettings/fileSystemWidth`` at once), closed once the
    /// writers are done.
    let lanes: FileSystemLanes
    /// Folders that couldn't be given the quarantine by their path (their claims), for the directory pass; and whether there are any, which
    /// stops the planner from asking for more.
    let foldersLeft = Mutex<[Int]>([])
    let leavesFolders = Atomic<Bool>(false)
    /// Failures recorded without stopping (duplicates under ``DuplicatePolicy/fail``, and kinds that can't replace each
    /// other): the first, thrown at the end with ``ExtractionSettings/stopsOnFirstFailure``.
    private let firstUnstopping = Mutex<EntryError<Source.Failure>?>(nil)
    /// Files their sources deferred, parked by their writers until the planner queues them again (in any order here;
    /// ``Planner/requeueDeferred(_:)`` sorts them by push order).
    let parked = Mutex<[ParkedJob]>([])
    /// Files and copies planned and not made (something kept there, or failed), by their paths in the planner's arena: what's at
    /// such a path is someone else's, and the passes after the writers leave it alone. Rare, so a list of these rather than a
    /// record of each file made (an `fstat` each).
    let notMade = Mutex<[Int]>([])

    func noteNotMade(_ path: Int) { notMade.withLock { $0.append(path) } }

    init(destination: Destination, source: Source, options: ExtractionSettings) {
        self.destination = destination
        self.source = source
        self.options = options
        let writers = max(1, options.writers)
        queue = JobQueue(capacity: max(1, options.queueCapacity), pathBytes: options.queuePathBytes, consumers: writers)
        timings = options.collectsTimings ? WorkTimings() : nil
        let lanes = max(1, options.fileSystemWidth)
        writerPaths = RawStorage(byteCount: (writers + lanes) * WriterCore.pathCapacity, alignment: RawStorage.small)
        jobStates = options.duplicates == .keepLast ? JobStates(waiters: writers + 1, onWait: options.onJobWait) : nil
        self.lanes = FileSystemLanes(
            count: lanes, submitters: writers, destination: destination,
            slots: options.volumeSlots ?? VolumeSlots.shared(for: destination.root), paths: writerPaths, from: writers,
            waitingBytes: options.waitingBytes, onBlockWait: options.onBlockWait
        )
        // Unsafe: an unowned reference that isn't checked. Safe: this context owns the lanes, and waits for every file published
        // before it goes (`finishFiles`, in `Extraction.run`).
        unsafe self.lanes.maker = self
    }

    deinit {
        // Closed after the writers already; this covers any path that didn't get there.
        lanes.close()
    }

    /// Makes the large files' slots and index pool, if they aren't yet: the planner's alone, before it takes an index.
    func makeLargeFileTables() {
        guard largeFileTables == nil else { return }
        let count = max(1, options.largeFileSlots)
        largeFileTables = (LargeFileTable(count: count, writers: max(1, options.writers)), AsyncIndexPool(count: count))
    }

    /// The large files' slots: only once a job (or the planner's own claim) names one, after ``makeLargeFileTables()``.
    var largeFiles: LargeFileTable {
        guard let tables = largeFileTables else { preconditionFailure("a large file before its slots were made") }
        return tables.slots
    }

    /// Their free indexes: as ``largeFiles``.
    var freeLargeFiles: AsyncIndexPool {
        guard let tables = largeFileTables else { preconditionFailure("a large file before its slots were made") }
        return tables.free
    }

    var stoppingFailure: EntryError<Source.Failure>? { stopping.withLock { $0 } }

    /// The stopping failure as the planner and the passes throw it: Disk's own as it is, a source's as ``DiskError/stopped``
    /// (the extraction's error carries the source's own).
    var stoppingDiskFailure: DiskError? {
        switch stoppingFailure {
        case let .disk(error): error
        case .source: .stopped
        case nil: nil
        }
    }

    /// Records a failure: the first stops everything (with ``ExtractionSettings/stopsOnFirstFailure``, or `stopping`);
    /// otherwise it's listed and the extraction goes on.
    func fail(_ error: EntryError<Source.Failure>, path: @autoclosure () -> String, tag: Int, stopping force: Bool = false) {
        if force || options.stopsOnFirstFailure {
            stopping.withLock { if $0 == nil { $0 = error } }
            stopped.store(true, ordering: .relaxed)
            // Whoever waits for a job (a replacement) stops waiting, and a writer that waits for memory gets some.
            jobStates?.stop()
            lanes.dropFiles()
        } else {
            let failure = EntryFailure(path: path(), tag: tag, error: error)
            failures.withLock { $0.append(failure) }
        }
    }

    /// Records a failure that doesn't stop the extraction whatever the settings say (a duplicate the policy refuses):
    /// listed, and with ``ExtractionSettings/stopsOnFirstFailure`` thrown once everything else is extracted.
    func failWithoutStopping(_ error: EntryError<Source.Failure>, path: String, tag: Int) {
        failures.withLock { $0.append(EntryFailure(path: path, tag: tag, error: error)) }
        firstUnstopping.withLock { if $0 == nil { $0 = error } }
    }

    /// The first failure recorded without stopping, if any.
    var unstoppingFailure: EntryError<Source.Failure>? { firstUnstopping.withLock { $0 } }

    var isStopped: Bool { stopped.load(ordering: .relaxed) }
}

/// The large files' slots, each made the first time the planner takes its index: an extraction that plans no large
/// file (any source but a ``PieceSource``, or one with only whole files) makes none.
@safe
final class LargeFileTable: @unchecked Sendable {
    // Unchecked: slot `index` is made by the planner while it holds `index` (from `freeLargeFiles`), before it queues a
    // job naming it; writers reach a slot only through such jobs (the queue's lock orders the two), and a slot, once
    // made, stays until the table goes.
    private let slots: UnsafeMutablePointer<LargeFile?>
    private let count: Int
    private let writers: Int
    /// Every slot's path, one allocation (``LargeFile/pathCapacity`` bytes each): how many slots are made follows how many files are
    /// open at once.
    private let paths: RawStorage

    init(count: Int, writers: Int) {
        self.count = count
        self.writers = writers
        paths = RawStorage(byteCount: count * LargeFile.pathCapacity, alignment: RawStorage.small)
        // Unsafe: a raw allocation of `count` slots. Safe: owned by the table, freed in `deinit`.
        unsafe slots = .allocate(capacity: count)
        // Unsafe: initializes them. Safe: all `count` of the slots just allocated, to `nil`.
        unsafe slots.initialize(repeating: nil, count: count)
    }

    deinit {
        // Unsafe: deinitializes the slots. Safe: the `count` slots `init` initialized (each `nil` or a slot made since).
        unsafe slots.deinitialize(count: count)
        // Unsafe: frees them. Safe: `init`'s allocation, once.
        unsafe slots.deallocate()
    }

    /// Slot `index`, made by the planner (``make(_:)``) before any job named it.
    subscript(index: Int) -> LargeFile {
        precondition(index >= 0 && index < count, "a large-file slot out of range")
        // Unsafe: reads a slot without a lock. Safe: within the slots (checked above), and made before any job named
        // it (the queue's lock orders the planner's write before this read).
        return unsafe slots[index]!
    }

    /// Slot `index`, made if this is its first use. The planner's alone, while it holds `index`.
    func make(_ index: Int) -> LargeFile {
        precondition(index >= 0 && index < count, "a large-file slot out of range")
        // Unsafe: reads a slot without a lock. Safe: within the slots (checked above); only the planner writes one,
        // and it's the caller, holding the index.
        if let slot = unsafe slots[index] { return slot }
        let slot = LargeFile(writers: writers, path: LargeFile.Path(paths, at: index * LargeFile.pathCapacity))
        // Unsafe: writes the slot. Safe: as above; no job names this index yet, so no writer reads it.
        unsafe slots[index] = slot
        return slot
    }
}

/// A file written in pieces, by any writer, as they arrive.
final class LargeFile: @unchecked Sendable {
    // Unchecked: set by the planner before the file's first piece is queued; the turn state is in a `Mutex`.
    /// The NUL-terminated path, copied by the planner.
    let path: Path
    var pathCount = 0
    var directory: Int32 = -1
    var leaf = 0
    /// The file, from the planner's `open` to the close by whoever finishes it (the last piece's writer, or the planner
    /// if it fails first).
    let file = DescriptorSlot(empty: .largeFile)
    /// The file's descriptor, or -1.
    var descriptor: Int32 { file.descriptor }
    var size = 0
    var metadata = EntryMetadata()
    var mode: mode_t = 0
    var deferred = false
    var tag = 0
    /// The file's sequence number in ``JobStates`` (-1: none): it ends when the file is finished or abandoned.
    var sequence = -1
    // A sparse file's (its `size` is what's stored); set by the planner, then read and moved on by the job whose turn it is:
    var map = SparseMap()
    var cursor = SparseMap.Cursor()
    /// ``Sys/holeBlockSize(_:)``.
    var holeBlockSize = 0
    /// Its size isn't set yet, and its pieces don't make it, or make it at a cost (APFS).
    var needsSize = false
    /// The first hole not punched yet (``SparseMap/hole(_:)``), and where the bytes written so far end in the file.
    var nextHole = 0
    var writtenEnd = 0
    /// Whether small holes are written as zeros, then punched (``writeStretch(_:count:slots:)``): until a write that has them fails.
    var fillsHoles = false
    /// The storage policy, or `nil` for a plain file.
    var policy: StoragePolicy?
    var chunkCount = 0
    /// Pieces not yet written, plus one the planner holds until it queues the last.
    let outstanding = Atomic<Int>(0)

    /// Pieces are written in order: piece `next` writes now (a compressed one at `forkOffset` in the fork). Pieces that
    /// come to their turn early (compressed ones compress in parallel first) wait here.
    private struct Turn: ~Copyable {
        var next = 0
        var forkOffset = 0
        var failed = false
        /// A piece's own failure was reported (``fail(_:report:)``): one per file.
        var reported = false
        var waiters: WaiterQueue<Waiter>
    }

    /// A piece (the key) waiting for its turn.
    private typealias Waiter = KeyedWaiter<Bool>

    private let turn: Mutex<Turn>

    /// Bytes for a path and its NUL.
    static var pathCapacity: Int { Int(PATH_MAX) + 1 }

    /// ``pathCapacity`` bytes of a storage the table's slots share, this file's alone.
    @safe
    struct Path {
        private let storage: RawStorage
        let base: UnsafeMutableRawPointer

        init(_ storage: RawStorage, at offset: Int) {
            self.storage = storage
            // Unsafe: a pointer into the storage, kept. Safe: within it (the table's slots lie one after another), and `storage` is
            // kept with it.
            unsafe base = storage.base + offset
        }
    }

    init(writers: Int, path: Path) {
        self.path = path
        turn = Mutex(Turn(waiters: WaiterQueue(capacity: writers)))
    }

    /// The path (`pathCount` bytes in its storage, which this slot owns).
    var pathRef: PathRef {
        // Unsafe: a reference to the slot's path bytes. Safe: `pathCount` bytes of storage this slot owns, read only
        // while the slot's file is being written (the slot lives as long as the extraction).
        unsafe PathRef(path.base, count: pathCount)
    }

    func resetTurns(forkOffset: Int) {
        turn.withLock { turn in
            turn.next = 0
            turn.forkOffset = forkOffset
            turn.failed = false
            turn.reported = false
        }
    }

    var progress: (failed: Bool, forkOffset: Int) {
        turn.withLock { ($0.failed, $0.forkOffset) }
    }

    /// Suspends until it's `piece`'s turn to write the fork: where its chunks go, or `nil` if an earlier piece failed.
    nonisolated(nonsending) func waitForTurn(_ piece: Int) async -> Int? {
        let now: Int?? = turn.withLock { turn in
            if turn.failed { return .some(nil) }
            return turn.next == piece ? .some(turn.forkOffset) : nil
        }
        if let now { return now }
        let proceed = await wait(in: turn) { turn, continuation in
            if turn.failed { return false }
            if turn.next == piece { return true }
            turn.waiters.append(Waiter(key: piece, continuation: continuation.take()!))
            return nil
        }
        return proceed ? turn.withLock { $0.forkOffset } : nil
    }

    /// Passes the turn to the next piece, with the fork's new end (`nil`: unchanged, after a failed write).
    func passTurn(forkOffset: Int?) {
        let next: Waiter? = turn.withLock { turn in
            if let forkOffset { turn.forkOffset = forkOffset }
            turn.next += 1
            let piece = turn.next
            return turn.waiters.removeFirst { $0.key == piece }
        }
        if let next { next.continuation.resume(returning: true) }
    }

    /// Fails the file with a piece's own error, reported (`report`) unless an earlier piece's was: one failure per file.
    /// Pieces waiting for their turn, and later ones, end without writing or reporting anything (a failure of theirs
    /// that only says an earlier piece failed became the extraction's, in place of the volume's `ENOSPC`).
    func fail(_ error: DiskError, report: (DiskError) -> Void) {
        let first = turn.withLock { turn -> Bool in
            defer { turn.reported = true }
            return !turn.reported
        }
        if first { report(error) }
        failTurns()
    }

    /// Marks the file failed: pieces waiting for their turn, and later ones, don't write.
    func failTurns() {
        let waiting = turn.withLock { turn in
            turn.failed = true
            return turn.waiters.removeAll()
        }
        waiting.resumeAll(returning: false)
    }
}
