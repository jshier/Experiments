import Clocks
import ComposableArchitecture
import Disk
import Foundation
import NativeArchives
import System

/// The app: archives being expanded, the progress window, and failures to report.
///
/// - Opening archives adds an ``Expansion`` per archive; each starts on mount and they run concurrently.
/// - The progress window appears only once something has been expanding for ``windowDelay`` (Archive Utility shows
///   nothing for quick expansions) and closes when the last one ends.
/// - While it's visible, ``pollInterval`` ticks of the clock read each expansion's counters from the expander. Nothing
///   is observed per entry: the writers bump relaxed atomics and this polls them. Each tick's byte count is also a
///   sample for the row's throughput (``Throughput``: bytes written to disk per second, over the last 2 s of ticks).
/// - An archive that needs a password or key shows the window at once: its row is the prompt.
/// - A finished expansion is revealed in the Finder if the setting is on; a failed one queues an alert naming it, and
///   so does one that finished with a warning (its volume couldn't quarantine or make some items).
@Feature public struct Archiver {
    public struct State {
        public var alerts: [FailureAlert] = []
        public var expansions: [Expansion.State] = []
        public var isProgressWindowVisible = false

        public init(alerts: [FailureAlert] = [], expansions: [Expansion.State] = [], isProgressWindowVisible: Bool = false) {
            self.alerts = alerts
            self.expansions = expansions
            self.isProgressWindowVisible = isProgressWindowVisible
        }

        /// A row is asking for a password or key: its window needs the keyboard.
        public var isAwaitingCredential: Bool { expansions.contains { $0.credentialRequest != nil } }

        /// Nothing running and nothing to report: the app may quit.
        public var isIdle: Bool { expansions.isEmpty && alerts.isEmpty }
    }

    public enum Action {
        case alertDismissed
        case archivesOpened([URL])
        case expansions(Expansion.State.ID, Expansion.Action)
        /// The app is quitting (the Quit command, logout, `SIGTERM`): stop every expansion, as each row's cancel
        /// button does (``Expansion/State/cancel``), so nothing staged is left behind.
        case quitRequested
    }

    /// How long expansion runs before the window appears.
    public static let windowDelay = Duration.milliseconds(500)
    /// How often the window reads progress.
    public static let pollInterval = Duration.milliseconds(250)

    @FeatureEnvironment(\.archiveExpander) var archiveExpander
    @FeatureEnvironment(\.continuousClock) var clock
    @FeatureEnvironment(\.uuid) var uuid
    @FeatureEnvironment(\.workspace) var workspace

    public init() {}

    public var body: some Feature {
        Update { state, action in
            switch action {
            case .alertDismissed:
                if !state.alerts.isEmpty { state.alerts.removeFirst() }

            case let .archivesOpened(archives):
                for archive in archives {
                    // Any volume of a RAR set expands the whole set: another volume of one already expanding (or
                    // opened with it) is the same archive.
                    if let set = Self.volumeSet(of: archive), state.expansions.contains(where: { Self.volumeSet(of: $0.archive) == set }) {
                        continue
                    }
                    state.expansions.append(Expansion.State(id: uuid(), archive: archive))
                }

            case let .expansions(id, .expansionFinished(outcome)):
                guard let index = state.expansions.firstIndex(where: { $0.id == id }) else { return }
                let archive = state.expansions.remove(at: index).archive
                switch outcome {
                case let .expanded(item, warning):
                    if let warning {
                        state.alerts.append(FailureAlert(id: uuid(), archive: archive, message: warning, kind: .warning))
                    }
                    store.addTask {
                        if workspace.revealsExpandedItems { await workspace.reveal(item) }
                    }
                case let .failed(message):
                    state.alerts.append(FailureAlert(id: uuid(), archive: archive, message: message))
                case .cancelled:
                    break
                case .needsCredential:
                    // Never sent as a finish: the expansion asks (`credentialRequested`) and stays.
                    break
                }

            case .expansions(_, .credentialRequested):
                // The row is the prompt: show it now, not after the delay.
                state.isProgressWindowVisible = true

            case .expansions:
                break

            case .quitRequested:
                // Each expansion's own trigger: nothing is sent on a row's behalf.
                store.addTask {
                    for expansion in store.expansions {
                        try expansion.cancel()
                    }
                }
            }
        }
        .forEach(\.expansions) {
            Expansion()
        }
        // The last expansion ending closes the window in the same change that removes its row.
        .onChange(of: store.expansions.isEmpty) { state in
            if state.expansions.isEmpty { state.isProgressWindowVisible = false }
        }
        // `run(id:)` cancels its previous run when the id changes: the wait ends with the last expansion, the timer
        // with the window. (TCA26 cancels nothing else on its own: an `addTask` runs until it ends or is cancelled.)
        .run(id: store.expansions.isEmpty) {
            try await showWindowAfterDelay()
        }
        .run(id: store.isProgressWindowVisible) {
            try await pollWhileVisible()
        }
    }

    /// Shows the window once something has been expanding for ``windowDelay``, unless it's already up (a prompt).
    private func showWindowAfterDelay() async throws {
        guard !store.expansions.isEmpty, !store.isProgressWindowVisible else { return }
        try await clock.sleep(for: Self.windowDelay)
        try store.modify { $0.isProgressWindowVisible = true }
    }

    /// Reads progress at once, then on every ``pollInterval`` tick, while the window is up.
    private func pollWhileVisible() async throws {
        guard store.isProgressWindowVisible else { return }
        // NB: As in TCA26's examples, the timer goes through `AnyClock`.
        // (`self.` is needed: `AnyClock(clock)` doesn't type-check, and SwiftFormat's redundantSelf would drop it.)
        // swiftformat:disable:next redundantSelf
        let clock = AnyClock(self.clock)
        try pollProgress()
        for await _ in clock.timer(interval: Self.pollInterval) {
            try pollProgress()
        }
    }

    /// The volume set `archive` belongs to, by its name (a RAR set's `name.partN.rar`, or `name.rar` and `name.r00` …):
    /// a key equal for all of its volumes, or `nil` if it isn't named as a volume.
    static func volumeSet(of archive: URL) -> String? {
        ArchiveExpansion.volumeSet(of: FilePath(archive.path(percentEncoded: false)))
    }

    /// Reads every running expansion's counters: its progress, and one more sample of its bytes for the throughput (a
    /// sample per tick whether or not anything changed, so a stalled expansion's rate falls to nothing).
    private func pollProgress() throws {
        let readings = store.expansions.compactMap { expansion in
            archiveExpander.progress(of: expansion.id).map { (expansion.id, $0) }
        }
        guard !readings.isEmpty else { return }
        try store.modify { state in
            for (id, reading) in readings {
                guard let index = state.expansions.firstIndex(where: { $0.id == id }) else { continue }
                state.expansions[index].progress = reading
                state.expansions[index].byteSamples = ExtractionProgress.Rate.recording(reading.bytes, in: state.expansions[index].byteSamples)
            }
        }
    }
}

/// An expansion that failed, or finished with a warning, reported in an alert naming the archive.
public struct FailureAlert: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Nothing was expanded.
        case failure
        /// Expanded, but the volume couldn't hold everything (items unquarantined or not made).
        case warning
    }

    public let id: UUID
    public let archive: URL
    public let message: String
    public let kind: Kind

    public init(id: UUID, archive: URL, message: String, kind: Kind = .failure) {
        self.id = id
        self.archive = archive
        self.message = message
        self.kind = kind
    }

    public var title: LocalizedStringResource {
        switch kind {
        case .failure:
            LocalizedStringResource(
                "Unable to expand “\(archive.lastPathComponent)”.",
                comment: "Title of the alert for an archive that couldn't be expanded. The variable is the archive's file name."
            )
        case .warning:
            LocalizedStringResource(
                "“\(archive.lastPathComponent)” was expanded with a warning.",
                comment: "Title of the alert for an archive expanded onto a volume that couldn't hold all of it (a USB drive, a network volume). The variable is the archive's file name."
            )
        }
    }
}
