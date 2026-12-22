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
        settings: @escaping @Sendable () -> ExpansionSettings = { ExpansionSettings() }
    ) {
        self.journal = journal
        self.admission = admission
        self.resources = resources
        self.settings = settings
    }

    /// Whether a removal of a discarded or abandoned staging directory is still running (Disk removes them in the
    /// background), for quitting to wait on.
    public static var hasPendingRemovals: Bool { ArchiveExpansion.hasPendingRemovals }

    /// Waits for every removal started so far.
    public static func waitForRemovals() async {
        await ArchiveExpansion.waitForRemovals()
    }

    /// `@concurrent`: the features call it from the main actor, where a nonisolated async function would otherwise run
    /// (approachable concurrency). Its bookkeeping (the journal's write, the activity, the log) then waited on a main
    /// thread busy launching the app: ~46 ms after each archive was published, every expansion of a launch at once.
    @concurrent
    public func expand(_ archive: URL, id: UUID, credentials: ArchiveCredentials, selection: ExpansionSelection?) async -> ExpansionOutcome {
        let progress = ExtractionProgress()
        let started = ContinuousClock.now
        let path = FilePath(archive.path(percentEncoded: false))
        let folder = path.removingLastComponent()
        running.withLock { $0[id] = Running(name: archive.lastPathComponent, progress: progress, started: started) }
        beginActivity()
        journal?.begin(folder)
        defer {
            running.withLock { $0[id] = nil }
            endActivity()
            journal?.end(folder)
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
                // The inspector's choice: only those entries, re-rooted at their common parent.
                if let selection {
                    options.selection = selection.entries
                    options.disk.strippedComponents = selection.strippedComponents
                }
                let result = try await ArchiveExpansion.expand(
                    path, credentials: credentials, progress: progress, options: options, copiesQuarantine: !settings.ignoresQuarantine,
                    // Archives opened together start as the machine and their volumes take them: ones of few entries at once,
                    // Xcode-sized ones on one volume in turn, the next starting as the last finishes (together they took as
                    // long or longer: Unwrap/DESIGN.md, "Archives together").
                    admission: admission
                )
                // Every shortfall in the log (hard links copied and flags dropped too); the user is told only of
                // what they should act on.
                let shortfalls = result.summary.shortfalls
                for note in shortfalls.notes {
                    Self.log.notice("\(archive.lastPathComponent, privacy: .public): \(note, privacy: .public)")
                }
                // Entries the archive repeated, the first kept as Archive Utility keeps it: logged, not shown.
                let dropped = result.summary.duplicatesDropped
                if dropped > 0 {
                    Self.log.notice("\(archive.lastPathComponent, privacy: .public): \(dropped) entries not expanded: an earlier entry had the same name")
                }
                return .expanded(URL(filePath: result.path.string), warning: ArchiveExpansion.warning(for: result.summary))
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
