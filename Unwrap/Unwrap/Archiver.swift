import Clocks
import ComposableArchitecture
import Disk
import Foundation
import NativeArchives

/// The app: archives being expanded, the progress window, and failures to report.
///
/// - Opening archives queues an ``OpenRequest``: telling whether one is open already asks the disk, which waits off the
///   main actor (``ArchiveIdentifier``). Only the new archives are asked about, and what's answered is opened in one change
///   of the state, against what's open then: an archive opened twice in quick succession is still opened once. Requests
///   keep their order, but one whose disk (a server) takes over ``turnDelay`` lets those behind it go ahead.
/// - Each archive then gets an ``Expansion``, which starts on mount; they run concurrently.
/// - The progress window appears only once something has been expanding for ``windowDelay`` (Archive Utility shows
///   nothing for quick expansions) and closes when the last one ends.
/// - While it's visible, ``pollInterval`` ticks of the clock read each expansion's counters from the expander. Nothing
///   is observed per entry: the writers bump relaxed atomics and this polls them. Each tick's byte count is also a
///   sample for the row's throughput (``Throughput``: bytes written to disk per second, over the last 2 s of ticks).
/// - An archive that needs a password or key shows the window at once: its row is the prompt.
/// - A finished expansion is revealed in the Finder if the setting is on; a failed one queues an alert naming it, and
///   so does one that finished with a warning (its volume couldn't quarantine or make some items, or the archive is
///   damaged beside what it lists).
@Feature public struct Archiver {
    public struct State {
        public var alerts: [FailureAlert] = []
        public var expansions: [Expansion.State] = []
        /// One per inspector window, in the order they opened.
        public var inspectors: [Inspector.State] = []
        /// An inspector whose window should come forward (its archive was opened again).
        public var inspectorFocusRequest: FocusRequest?
        /// The window a plain launch shows: expand or inspect an archive.
        public var isLaunchWindowVisible = false
        public var isProgressWindowVisible = false
        /// Archives to open, not yet known to be new ones: each request is being looked at, or waits its turn.
        public var openRequests: [OpenRequest] = []

        public init(
            alerts: [FailureAlert] = [], expansions: [Expansion.State] = [], inspectors: [Inspector.State] = [],
            isLaunchWindowVisible: Bool = false, isProgressWindowVisible: Bool = false
        ) {
            self.alerts = alerts
            self.expansions = expansions
            self.inspectors = inspectors
            self.isLaunchWindowVisible = isLaunchWindowVisible
            self.isProgressWindowVisible = isProgressWindowVisible
        }

        /// A row is asking for a password or key: its window needs the keyboard.
        public var isAwaitingCredential: Bool { expansions.contains { $0.credentialRequest != nil } }

        /// Nothing running or about to, nothing to report, and no window someone is using: the app may quit.
        public var isIdle: Bool {
            openRequests.isEmpty && expansions.isEmpty && alerts.isEmpty && inspectors.isEmpty && !isLaunchWindowVisible
        }
    }

    public enum Action {
        /// The failure alert's OK button: the next queued alert, if any, shows.
        case alertOKButtonTapped
        /// The open panel's choice (none: cancelled), for one action whatever the setting says.
        case archivesChosen([URL], OpenAction)
        /// Archives dropped on one half of the launch window: that half's action, whatever the setting says.
        case archivesDropped([URL], OpenAction)
        /// Archives opened from the Finder (double-clicked, `open`, the Dock): expanded or inspected as the setting says.
        case archivesOpened([URL])
        /// The launch window's Choose Archives… buttons: the open panel for that half's action.
        case chooseArchivesButtonTapped(OpenAction)
        /// File › Expand Archive… (⌘O) and Inspect Archive… (⇧⌘O): the open panel for that action.
        case chooseArchivesMenuItemSelected(OpenAction)
        case expansions(Expansion.State.ID, Expansion.Action)
        case inspectors(Inspector.State.ID, Inspector.Action)
        case launchWindowClosed
        /// A plain launch, or reopening with nothing to show.
        case launchWindowRequested
        /// The app is quitting (the Quit command, logout, `SIGTERM`): stop every expansion, as each row's cancel
        /// button does (``Expansion/State/cancel``), so nothing staged is left behind.
        case quitRequested
        /// The Expand with Unwrap and Inspect with Unwrap services (Finder's context menu, the Services menu): that
        /// action, whatever the setting says.
        case serviceInvoked([URL], OpenAction)
    }

    /// How long expansion runs before the window appears.
    public static let windowDelay = Duration.milliseconds(500)
    /// How often the window reads progress.
    public static let pollInterval = Duration.milliseconds(250)
    /// How long an answered request waits for those before it.
    public static let turnDelay = Duration.milliseconds(250)

    @FeatureEnvironment(\.archiveExpander) var archiveExpander
    @FeatureEnvironment(\.archiveIdentifier) var archiveIdentifier
    @FeatureEnvironment(\.archiveInspector) var archiveInspector
    @FeatureEnvironment(\.continuousClock) var clock
    @FeatureEnvironment(\.uuid) var uuid
    @FeatureEnvironment(\.workspace) var workspace
    /// What tells each archive open now from others (``ArchiveIdentifier``), as answered when it was opened.
    @FeatureState var identities: [URL: String] = [:]
    /// The last request's number.
    @FeatureState var lastOpenRequest = 0

    public init() {}

    public var body: some Feature {
        Update { state, action in
            switch action {
            case .alertOKButtonTapped:
                if !state.alerts.isEmpty { state.alerts.removeFirst() }

            case let .archivesChosen(archives, action),
                 let .archivesDropped(archives, action),
                 let .serviceInvoked(archives, action):
                // A cancelled panel leaves the launch window up.
                guard !archives.isEmpty else { return }
                state.isLaunchWindowVisible = false
                open(archives, as: action, in: &state)

            case let .archivesOpened(archives):
                // An installer package is looked into, whatever the setting says: a double-click that expanded one beside itself would
                // surprise someone who meant to install it. The menu and the services do as they say.
                let action = workspace.openAction
                guard action == .expand else { return open(archives, as: action, in: &state) }
                let packages = archives.filter { ["pkg", "mpkg"].contains($0.pathExtension.lowercased()) }
                let others = archives.filter { !packages.contains($0) }
                if !packages.isEmpty { open(packages, as: .inspect, in: &state) }
                if !others.isEmpty { open(others, as: action, in: &state) }

            case let .chooseArchivesButtonTapped(action), let .chooseArchivesMenuItemSelected(action):
                store.addTask {
                    let archives = await workspace.chooseArchives(for: action)
                    try store.send(.archivesChosen(archives, action))
                }

            case .inspectors:
                break

            case .launchWindowClosed:
                state.isLaunchWindowVisible = false

            case .launchWindowRequested:
                state.isLaunchWindowVisible = true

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
                // Inspectors close (their reads are cancelled as they dismount); each expansion is stopped through its
                // own trigger: nothing is sent on a row's behalf.
                state.inspectors = []
                state.isLaunchWindowVisible = false
                state.openRequests = []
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
        .forEach(\.inspectors) {
            Inspector()
        }
        .onEvent(ExtractionRequested.self) { request, state in
            var expansion = Expansion.State(id: uuid(), archive: request.archive, selection: request.selection)
            expansion.credentials = request.credentials
            state.expansions.append(expansion)
        }
        .onEvent(InspectorClosed.self) { id, state in
            state.inspectors.removeAll { $0.id == id }
            // Its read was cancelled as it dismounted; its tree and layouts go with the window.
            archiveInspector.close(id)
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

    /// Expands or inspects each archive, once it's known which are open already.
    private func open(_ archives: [URL], as action: OpenAction, in state: inout State) {
        lastOpenRequest += 1
        let request = OpenRequest(id: lastOpenRequest, archives: archives, action: action)
        state.openRequests.append(request)
        // User-initiated, as what it opens: the person is waiting for it.
        store.addTask(priority: .userInitiated) {
            try await answer(request)
        }
    }

    /// Asks about `request`'s archives, and opens them in turn, or without waiting for it after ``turnDelay``. (Quitting
    /// drops requests: then there's nothing to open.)
    private func answer(_ request: OpenRequest) async throws {
        let identities = await archiveIdentifier.identities(of: request.archives)
        try store.modify { state in
            guard let index = state.openRequests.firstIndex(where: { $0.id == request.id }) else { return }
            state.openRequests[index].identities = identities
            while state.openRequests.first?.identities != nil {
                open(state.openRequests.removeFirst(), in: &state)
            }
        }
        guard store.openRequests.contains(where: { $0.id == request.id }) else { return }
        try await clock.sleep(for: Self.turnDelay)
        try store.modify { state in
            guard let index = state.openRequests.firstIndex(where: { $0.id == request.id }) else { return }
            open(state.openRequests.remove(at: index), in: &state)
        }
    }

    /// Expands or inspects each archive. Any volume of a set stands for the whole set: another volume of one
    /// already expanding (or opened with it) is the same archive, and so is one already inspected (its window comes
    /// forward instead, by the app delegate's observation of the inspectors).
    private func open(_ request: OpenRequest, in state: inout State) {
        defer {
            let opened = Set(state.expansions.map(\.archive) + state.inspectors.map(\.archive))
            identities = identities.filter { opened.contains($0.key) }
        }
        for archive in request.archives {
            let identity = request.identities?[archive]
            func isSame(_ other: URL) -> Bool {
                other == archive || identity != nil && identities[other] == identity
            }
            defer { if identities[archive] == nil { identities[archive] = identity } }
            switch request.action {
            case .expand:
                guard !state.expansions.contains(where: { $0.selection == nil && isSame($0.archive) }) else { continue }
                state.expansions.append(Expansion.State(id: uuid(), archive: archive))
            case .inspect:
                if let open = state.inspectors.first(where: { isSame($0.archive) }) {
                    // Already open: its window comes forward (the app delegate observes the request).
                    state.inspectorFocusRequest = FocusRequest(id: open.id, serial: (state.inspectorFocusRequest?.serial ?? 0) + 1)
                    continue
                }
                state.inspectors.append(Inspector.State(id: uuid(), archive: archive))
            }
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

/// Archives asked for together, for one action.
public struct OpenRequest: Equatable, Identifiable, Sendable {
    public let id: Int
    public let archives: [URL]
    public let action: OpenAction
    /// What tells its archives from others, once that's answered.
    public var identities: [URL: String]?

    public init(id: Int, archives: [URL], action: OpenAction) {
        self.id = id
        self.archives = archives
        self.action = action
    }
}

/// A window to bring forward: a new serial each time, so asking twice for the same one is a change.
public struct FocusRequest: Equatable, Sendable {
    public let id: UUID
    public let serial: Int

    public init(id: UUID, serial: Int) {
        self.id = id
        self.serial = serial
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
        case .failure: .alertUnableToExpand(archive: archive.lastPathComponent)
        case .warning: .alertExpandedWithWarning(archive: archive.lastPathComponent)
        }
    }
}
