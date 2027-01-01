public import BytesAsync
import Disk
import Foundation
import NativeArchives
import OSLog
import Synchronization
import System

/// The expander the app runs: NativeArchives' `ArchiveExpansion` (what `unwrap` does without `-d`), with one
/// `ExtractionProgress` per running expansion, polled by the UI.
public final class LiveArchiveExpander: ArchiveExpander {
    /// The app's one expander: the features that start expansions (``Expansion``) and the one that polls them
    /// (``Archiver``) must reach the same registry of running expansions.
    static let shared = LiveArchiveExpander()

    /// An expansion in flight: its counters, and what the first-fraction log line needs.
    private struct Running {
        let name: String
        let progress: ExtractionProgress
        let started: ContinuousClock.Instant
        /// Whether a poll has yet read a fraction the bar can show.
        var hasShownFraction = false
    }

    private let running = Mutex<[UUID: Running]>([:])

    /// What expansions for previews and drags left staged, by their ids, until it's discarded. Discarding happens under
    /// the lock: whoever finds nothing here knows the removals are already kept (``waitForRemovals()``).
    private let staged = Mutex<[UUID: Staged]>([:])

    private struct Staged {
        let directory: Destination
        /// Items being moved out of it: it isn't closed under them.
        var moves = 0
        /// Not wanted any more: discarded as the last of those ends.
        var isDiscarded = false
    }

    /// The folder previews are staged in, made when the first one is.
    private let previewFolder: URL

    /// The bundle's identifier as the subsystem: `com.jonshier.Unwrap`, or `com.jonshier.Unwrap.debug` for a
    /// Debug build.
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.jonshier.Unwrap", category: "expansion")

    /// The App Nap opt-out held while anything expands, and how many expansions hold it.
    private let activity = Mutex<(holders: Int, token: any NSObjectProtocol?)>((0, nil))

    /// Where expansions run, for the next launch to sweep if this process ends before their staging directories are
    /// removed (`nil`: none kept, as in tests, which mustn't write the app's own).
    private let journal: SweepJournal?

    /// The settings for an expansion, read as it starts: the Settings window's for the app, fixed ones for tests (which
    /// mustn't read the app's defaults).
    private let settings: @Sendable () -> ExpansionSettings

    /// Where expansions wait while others run: the process's for the app (every expansion counted), or `nil` (tests:
    /// each starts at once, or shares one of its own, never the process's).
    private let admission: ExpansionAdmission?

    /// The machine expansions run on: each format takes from it the decoders, memory, and widths it can use.
    private let resources: SystemResources

    public convenience init() {
        self.init(journal: .shared, admission: .shared) { LiveWorkspace.expansionSettings }
    }

    public init(
        journal: SweepJournal?, admission: ExpansionAdmission? = nil, resources: SystemResources = .current,
        previewFolder: URL = .temporaryDirectory.appending(path: "\(SweepJournal.appName) Previews"),
        settings: @escaping @Sendable () -> ExpansionSettings = { ExpansionSettings() }
    ) {
        self.journal = journal
        self.previewFolder = previewFolder
        self.admission = admission
        self.resources = resources
        self.settings = settings
    }

    /// Waits for every removal of a discarded or abandoned staging directory started so far (Disk removes them in the
    /// background), for quitting.
    public static func waitForRemovals() async {
        await ArchiveExpansion.waitForRemovals()
    }

    /// `@concurrent`: the features call it from the main actor, where a nonisolated async function would otherwise run
    /// (approachable concurrency). Its bookkeeping (the journal's write, the activity, the log) then waited on a main
    /// thread busy launching the app: ~46 ms after each archive was published, every expansion of a launch at once.
    @concurrent
    public func expand(
        _ archive: URL, id: UUID, credentials: ArchiveCredentials, selection: ExpansionSelection?, to destination: ExpansionDestination
    ) async -> ExpansionOutcome {
        let progress = ExtractionProgress()
        let started = ContinuousClock.now
        let path = FilePath(archive.path(percentEncoded: false))
        let folder = switch destination {
        case .besideArchive: path.removingLastComponent()
        case .preview: FilePath(previewFolder.path(percentEncoded: false))
        case let .promises(folder): FilePath(folder.path(percentEncoded: false))
        }
        running.withLock { $0[id] = Running(name: archive.lastPathComponent, progress: progress, started: started) }
        beginActivity()
        journal?.begin(folder)
        defer {
            running.withLock { $0[id] = nil }
            endActivity()
            // What's staged keeps its folder in the journal until it's discarded.
            if staged.withLock({ $0[id] == nil }) { journal?.end(folder) }
        }
        // The work runs at user-initiated priority at least, whatever the caller's: a GUI app in the background (no
        // window yet, not frontmost) otherwise ran its writers at background QoS, every thread at priority 4 on the
        // efficiency cores (Xcode's xip: minutes instead of 10 s). `withPriority` raises this task, keeping its
        // cancellation (the features' effects already ask for `.userInitiated`; this covers any other caller).
        let settings = settings()
        let outcome = await withPriority(.userInitiated) { () async -> ExpansionOutcome in
            do throws(ArchiveError) {
                var options = ArchiveOptions(resources: resources)
                options.diskCompression = settings.diskCompression
                options.disk.restoresTimestamps = !settings.ignoresDates
                // The inspector's choice: only those entries, re-rooted at their common parent.
                if let selection {
                    options.selection = selection.entries
                    options.disk.strippedComponents = selection.strippedComponents
                }
                let expanded: FilePath
                let summary: ArchiveSummary
                switch destination {
                case .besideArchive:
                    let result = try await ArchiveExpansion.expand(
                        path, credentials: credentials, progress: progress, options: options, copiesQuarantine: !settings.ignoresQuarantine,
                        // Archives opened together start as the machine and their volumes take them: ones of few entries at once,
                        // Xcode-sized ones on one volume in turn, the next starting as the last finishes (together they took as
                        // long or longer: Unwrap/DESIGN.md, "Archives together").
                        admission: admission
                    )
                    (expanded, summary) = (result.path, result.summary)
                case .preview, .promises:
                    if case .preview = destination {
                        try? FileManager.default.createDirectory(at: previewFolder, withIntermediateDirectories: true)
                    }
                    let result = try await ArchiveExpansion.stage(
                        path, in: folder, credentials: credentials, progress: progress, options: options,
                        copiesQuarantine: !settings.ignoresQuarantine, admission: admission
                    )
                    staged.withLock { $0[id] = Staged(directory: result.directory) }
                    (expanded, summary) = (result.directory.path, result.summary)
                }
                // Every shortfall in the log (hard links copied and flags dropped too); the user is told only of
                // what they should act on.
                let shortfalls = summary.shortfalls
                for note in shortfalls.notes {
                    Self.log.notice("\(archive.lastPathComponent, privacy: .public): \(note, privacy: .public)")
                }
                // Entries the archive repeated, the first kept as Archive Utility keeps it: logged, not shown.
                let dropped = summary.duplicatesDropped
                if dropped > 0 {
                    Self.log.notice("\(archive.lastPathComponent, privacy: .public): \(dropped) entries not expanded: an earlier entry had the same name")
                }
                let warning = ArchiveExpansion.warning(for: summary)
                guard case .preview = destination else { return .expanded(URL(filePath: expanded.string), warning: warning) }
                guard let file = staged.withLock({ try? $0[id]?.directory.onlyItem() }) else {
                    discardStaged(id, keepsFolder: true)
                    return .failed(String(localized: .stagedItemMissing))
                }
                return .expanded(URL(filePath: expanded.appending(String(decoding: file, as: UTF8.self)).string), warning: warning)
            } catch {
                if case let .credential(request) = error { return .needsCredential(request) }
                if Task.isCancelled || error.isCancellation { return .cancelled }
                // The failure as the package reported it (the call and the path, for file system errors), for
                // diagnosing from the system log: `log show --predicate 'subsystem == "com.jonshier.Unwrap"'` (`….debug` for a Debug build).
                Self.log.error(
                    "\(archive.path, privacy: .public): failed: \(String(describing: error), privacy: .public) [\(String(reflecting: error), privacy: .public)]"
                )
                return .failed(error.message)
            }
        }
        // One line per archive (for timing the app against the packages' command-line tools).
        let seconds = (ContinuousClock.now - started) / .seconds(1)
        Self.log.notice(
            "\(archive.lastPathComponent, privacy: .public): \(Self.summary(outcome), privacy: .public) in \(seconds, format: .fixed(precision: 3), privacy: .public) s, \(progress.entries, privacy: .public) entries, \(progress.bytes, privacy: .public) bytes, \(progress.storedBytes, privacy: .public) stored"
        )
        return outcome
    }

    // MARK: What's staged

    @concurrent
    public func move(_ path: String?, stagedBy id: UUID, to destination: URL) async throws(PromiseFailure) {
        let directory = staged.withLock { staged -> Destination? in
            guard let items = staged[id], !items.isDiscarded else { return nil }
            staged[id]?.moves += 1
            return items.directory
        }
        guard let directory else { throw .cancelled }
        defer { endMove(of: id) }
        do throws(DiskError) {
            // The path is the archive's word: one with `..` is refused, and a link on its way isn't followed.
            let item = if let path { Array(path.utf8) } else { try directory.onlyItem() }
            guard let item else { throw .system("rename", path: directory.path.string, .noSuchFileOrDirectory) }
            try directory.publishItem(at: EntryPath(validating: item.span.bytes), as: FilePath(destination.path(percentEncoded: false)))
        } catch {
            Self.log.error("\(path ?? "the item", privacy: .public): not moved to \(destination.path, privacy: .public): \(error.description, privacy: .public)")
            if case .system(_, _, .noSuchFileOrDirectory) = error { throw .failed(String(localized: .stagedItemMissing)) }
            throw .failed(ArchiveError.disk(error).message)
        }
    }

    @concurrent
    public func discard(_ id: UUID) async {
        discardStaged(id)
    }

    /// Discards whatever is still staged: the app is quitting.
    @concurrent
    public func discardEverything() async {
        for id in staged.withLock({ Array($0.keys) }) { discardStaged(id) }
    }

    /// - Parameter keepsFolder: The expansion itself hasn't ended: it takes its folder out of the journal as it does.
    private func discardStaged(_ id: UUID, keepsFolder: Bool = false) {
        let folder = staged.withLock { staged -> FilePath? in
            guard let items = staged[id] else { return nil }
            guard items.moves == 0 else {
                staged[id]?.isDiscarded = true
                return nil
            }
            staged[id] = nil
            if let removal = items.directory.discard() { ArchiveExpansion.keep(removal) }
            return items.directory.path.removingLastComponent()
        }
        if let folder, !keepsFolder { journal?.end(folder) }
    }

    private func endMove(of id: UUID) {
        let isLast = staged.withLock { staged in
            guard let items = staged[id] else { return false }
            staged[id]?.moves = items.moves - 1
            return items.moves == 1 && items.isDiscarded
        }
        if isLast { discardStaged(id) }
    }

    /// An outcome for the log.
    private static func summary(_ outcome: ExpansionOutcome) -> String {
        switch outcome {
        case let .expanded(url, warning): "expanded to \(url.path)\(warning == nil ? "" : ", with a warning")"
        case let .failed(message): "failed (\(message))"
        case .cancelled: "cancelled"
        case let .needsCredential(request): "needs \(request.kind)\(request.isRetry ? " (again)" : "")"
        }
    }

    /// Opts out of App Nap and idle sleep while the first expansion runs, until the last one ends.
    private func beginActivity() {
        activity.withLock { state in
            state.holders += 1
            if state.holders == 1 {
                state.token = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Expanding archives"
                )
            }
        }
    }

    private func endActivity() {
        activity.withLock { state in
            state.holders -= 1
            if state.holders == 0, let token = state.token {
                ProcessInfo.processInfo.endActivity(token)
                state.token = nil
            }
        }
    }

    public func progress(of id: UUID) -> ExpansionProgress? {
        guard let expansion = running.withLock({ $0[id] }) else { return nil }
        // Disk's reading as a row reads it (NativeArchives', shared with `unwrap`'s terminal rows).
        let counted = expansion.progress.read()
        let reading = ExpansionProgress(counted)
        // Debug level: kept only while someone streams it (`log stream --level debug`), to watch the window's polls.
        Self.log.debug(
            "poll: \(counted.entries, privacy: .public) of \(counted.expectedEntries, privacy: .public) entries, \(counted.bytes, privacy: .public) of \(counted.expectedBytes, privacy: .public) bytes, \(counted.fraction ?? -1, format: .fixed(precision: 3), privacy: .public)"
        )
        if !expansion.hasShownFraction, let fraction = reading.barFraction {
            // Once per expansion: when its row's bar stopped being indeterminate. (The window polls only once it's
            // up, ``Archiver/windowDelay`` after the first expansion starts, so that's the earliest this can be.)
            running.withLock { $0[id]?.hasShownFraction = true }
            let seconds = (ContinuousClock.now - expansion.started) / .seconds(1)
            Self.log.debug(
                "\(expansion.name, privacy: .public): bar determinate \(seconds, format: .fixed(precision: 3), privacy: .public) s after starting, at \(fraction, format: .fixed(precision: 3), privacy: .public)"
            )
        }
        return reading
    }
}
