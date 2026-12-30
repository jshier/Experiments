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
/// - A file previewed in an inspector, and the items dragged from one to the Finder, are expansions too
///   (``ExpansionDestination``): they show, stop, ask for passwords, fail, and hold up quitting as any other. What they
///   extract stays staged: a preview's until its panel closes, a drag's until each of its promises is kept
///   (``ItemDrag``: one extraction, whatever number the Finder asks for).
@Feature public struct Archiver {
    public struct State {
        public var alerts: [FailureAlert] = []
        /// Drags the Finder has asked something of, until it has everything (or stops asking).
        public var drags: [ItemDrag] = []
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
            openRequests.isEmpty && expansions.isEmpty && drags.isEmpty && alerts.isEmpty && inspectors.isEmpty && !isLaunchWindowVisible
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
        /// The Finder asks for an item dropped on it. (Not the inspector's: its window may close before the last is asked
        /// for.)
        case itemPromised(ItemPromise)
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
    /// How long a drag's items wait for the Finder to ask for the rest of them.
    public static let promisePatience = Duration.seconds(60)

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

            case let .itemPromised(promise):
                keep(promise, in: &state)

            case .launchWindowClosed:
                state.isLaunchWindowVisible = false

            case .launchWindowRequested:
                state.isLaunchWindowVisible = true

            case let .expansions(id, .expansionFinished(outcome)):
                guard let index = state.expansions.firstIndex(where: { $0.id == id }) else { return }
                let expansion = state.expansions.remove(at: index)
                let archive = expansion.archive
                switch outcome {
                case let .expanded(item, warning):
                    // What was entered was right: its inspector's next preview, drag, or extraction doesn't ask again.
                    if expansion.credentials != ArchiveCredentials(), let index = state.inspectors.firstIndex(where: { $0.archive == archive }) {
                        state.inspectors[index].credentials = expansion.credentials
                    }
                    // (A preview's warnings are about the archive or the temporary folder, not what's shown.)
                    if let warning, !expansion.isPreview {
                        state.alerts.append(FailureAlert(id: uuid(), archive: archive, message: warning, kind: .warning))
                    }
                    switch expansion.destination {
                    case .besideArchive:
                        store.addTask {
                            if workspace.revealsExpandedItems { await workspace.reveal(item) }
                        }
                    case let .preview(node, inspector):
                        guard let index = previewing(inspector, with: id, in: state) else { return discard([id]) }
                        state.inspectors[index].preview?.expansion = nil
                        state.inspectors[index].preview?.files[node] = Inspector.PreviewFile(expansion: id, url: item)
                    case .promises:
                        guard let index = state.drags.firstIndex(where: { $0.id == id }) else { return discard([id]) }
                        state.drags[index].phase = .staged
                        for promise in state.drags[index].waiting {
                            store.addTask(priority: .userInitiated) { try await move(promise) }
                        }
                    }
                case let .failed(message):
                    state.alerts.append(FailureAlert(id: uuid(), archive: archive, message: message))
                    end(expansion, .failed(message), in: &state)
                case .cancelled:
                    end(expansion, .cancelled, in: &state)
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
                // own trigger: nothing is sent on a row's behalf. Promises end with their extraction (one that hasn't
                // started, here), or as their item arrives.
                discard(state.inspectors.flatMap(\.previewExpansions))
                state.inspectors = []
                state.isLaunchWindowVisible = false
                state.openRequests = []
                for drag in state.drags where drag.phase == .extracting && !state.expansions.contains(where: { $0.id == drag.id }) {
                    end(drag.id, .cancelled, in: &state)
                }
                discard(state.drags.filter { $0.waiting.isEmpty && $0.phase == .staged }.map(\.id))
                state.drags.removeAll { $0.waiting.isEmpty }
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
        .onEvent(PreviewChanged.self) { change, state in
            // One file at a time: the one before is no longer waited for.
            stopPreviews(of: change.inspector, in: state)
            discard(change.discarded)
            guard let index = state.inspectors.firstIndex(where: { $0.id == change.inspector }) else { return }
            state.inspectors[index].preview?.expansion = nil
            // (Asked for as the panel closed or moved on: nobody waits for it.)
            guard let request = change.request, state.inspectors[index].preview?.item.node == request.node else { return }
            var expansion = Expansion.State(
                id: uuid(), archive: state.inspectors[index].archive, selection: request.selection,
                destination: .preview(node: request.node, inspector: change.inspector)
            )
            expansion.credentials = state.inspectors[index].credentials
            state.inspectors[index].preview?.expansion = expansion.id
            state.expansions.append(expansion)
        }
        .onEvent(InspectorClosed.self) { id, state in
            stopPreviews(of: id, in: state)
            discard(state.inspectors.filter { $0.id == id }.flatMap(\.previewExpansions))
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
                guard !state.expansions.contains(where: { $0.selection == nil && $0.destination == .besideArchive && isSame($0.archive) }) else { continue }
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

    // MARK: Previews

    /// The inspector `id`, if `expansion` is what its panel waits for.
    private func previewing(_ id: UUID, with expansion: UUID, in state: State) -> Int? {
        state.inspectors.firstIndex { $0.id == id && $0.preview?.expansion == expansion }
    }

    /// Cancels the extraction for inspector `id`'s preview, as its row's button would.
    private func stopPreviews(of id: UUID, in state: State) {
        let running = Set(state.expansions.filter { $0.isPreview(of: id) }.map(\.id))
        guard !running.isEmpty else { return }
        store.addTask {
            for expansion in store.expansions where running.contains(expansion.id) {
                try expansion.cancel()
            }
        }
    }

    /// Removes what the expansions `ids` left staged.
    private func discard(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        store.addTask {
            for id in ids { await archiveExpander.discard(id) }
        }
    }

    /// `expansion` came to nothing: whoever waits for it hears so. (A preview's panel closes, unless it has moved on.)
    private func end(_ expansion: Expansion.State, _ failure: PromiseFailure, in state: inout State) {
        switch expansion.destination {
        case .besideArchive:
            break
        case let .preview(_, inspector):
            guard let index = previewing(inspector, with: expansion.id, in: state) else { return }
            discard(state.inspectors[index].previewExpansions)
            state.inspectors[index].preview = nil
        case .promises:
            let id = expansion.id
            guard let rest = end(id, failure, in: &state) else { return }
            store.addTask { try await waitForRest(rest, of: id) }
        }
    }

    // MARK: Drags

    /// Starts the drag's one extraction with its first promise; the others wait for it, or take what it made.
    private func keep(_ promise: ItemPromise, in state: inout State) {
        if let index = state.drags.firstIndex(where: { $0.id == promise.drag }) {
            switch state.drags[index].phase {
            case .extracting:
                state.drags[index].waiting.append(promise)
            case .staged:
                state.drags[index].waiting.append(promise)
                store.addTask(priority: .userInitiated) { try await move(promise) }
            case let .ended(failure):
                promise.reply(failure)
                state.drags[index].unanswered.remove(promise.node)
                let rest = state.drags[index].unanswered
                if rest.isEmpty {
                    state.drags.remove(at: index)
                } else {
                    // The wait before was for more than these.
                    store.addTask { try await waitForRest(rest, of: promise.drag) }
                }
            }
            return
        }
        // Its window closed before anything was asked for (or the drag was given up): there's nothing to extract with.
        guard let inspector = state.inspectors.first(where: { $0.id == promise.inspector }) else { return promise.reply(.cancelled) }
        state.drags.append(ItemDrag(id: promise.drag, archive: inspector.archive, unanswered: Set(promise.nodes), waiting: [promise]))
        store.addTask(priority: .userInitiated) {
            let staging = await archiveInspector.staging(of: promise.inspector, nodes: promise.nodes)
            var rest: Set<Int32>?
            try store.modify { state in
                // Quitting meanwhile ended it.
                guard let index = state.drags.firstIndex(where: { $0.id == promise.drag }), state.drags[index].phase == .extracting else { return }
                // The window closed meanwhile, and the tree with it.
                guard let staging, let inspector = state.inspectors.first(where: { $0.id == promise.inspector }) else {
                    rest = end(promise.drag, .cancelled, in: &state)
                    return
                }
                state.drags[index].paths = staging.paths
                var expansion = Expansion.State(
                    id: promise.drag, archive: inspector.archive, selection: staging.selection,
                    destination: .promises(in: promise.destination.deletingLastPathComponent())
                )
                expansion.credentials = inspector.credentials
                state.expansions.append(expansion)
            }
            if let rest { try await waitForRest(rest, of: promise.drag) }
        }
    }

    /// The drag `id` came to nothing: every promise asked for hears so, and the rest will.
    ///
    /// - Returns: The items not asked for yet, for ``waitForRest(_:of:)``; `nil` when that was all.
    @discardableResult
    private func end(_ id: UUID, _ failure: PromiseFailure, in state: inout State) -> Set<Int32>? {
        guard let index = state.drags.firstIndex(where: { $0.id == id }) else { return nil }
        for promise in state.drags[index].waiting {
            promise.reply(failure)
            state.drags[index].unanswered.remove(promise.node)
        }
        state.drags[index].waiting = []
        state.drags[index].phase = .ended(failure)
        guard state.drags[index].unanswered.isEmpty else { return state.drags[index].unanswered }
        state.drags.remove(at: index)
        return nil
    }

    /// Moves a staged item to where it was promised, and tells the Finder. After the last one, what's staged goes.
    private func move(_ promise: ItemPromise) async throws {
        guard let drag = store.drags.first(where: { $0.id == promise.drag }) else { return promise.reply(.cancelled) }
        var failure: PromiseFailure?
        // One item is whatever came out, however the volume spells it.
        let path = promise.nodes.count == 1 ? nil : drag.paths[promise.node]
        if path == nil, promise.nodes.count > 1 {
            failure = .failed(String(localized: .stagedItemMissing))
        } else {
            do throws(PromiseFailure) {
                try await archiveExpander.move(path, stagedBy: promise.drag, to: promise.destination)
            } catch {
                failure = error
            }
        }
        promise.reply(failure)
        var isOver = true
        var rest: Set<Int32>?
        try store.modify { state in
            guard let index = state.drags.firstIndex(where: { $0.id == promise.drag }) else { return }
            if case let .failed(message) = failure, !state.drags[index].hasReportedFailure {
                state.drags[index].hasReportedFailure = true
                state.alerts.append(FailureAlert(id: uuid(), archive: state.drags[index].archive, message: message))
            }
            state.drags[index].waiting.removeAll { $0 == promise }
            state.drags[index].unanswered.remove(promise.node)
            isOver = state.drags[index].unanswered.isEmpty
            if isOver {
                state.drags.remove(at: index)
            } else if state.drags[index].waiting.isEmpty {
                rest = state.drags[index].unanswered
            }
        }
        if isOver {
            await archiveExpander.discard(promise.drag)
        } else if let rest {
            try await waitForRest(rest, of: promise.drag)
        }
    }

    /// Forgets the drag `id` if the Finder asks for nothing more for ``promisePatience`` (it can't say that it won't).
    private func waitForRest(_ unanswered: Set<Int32>, of id: UUID) async throws {
        try await clock.sleep(for: Self.promisePatience)
        var isOver = false
        try store.modify { state in
            guard let index = state.drags.firstIndex(where: { $0.id == id }), state.drags[index].waiting.isEmpty,
                  state.drags[index].unanswered == unanswered else { return }
            state.drags.remove(at: index)
            isOver = true
        }
        if isOver { await archiveExpander.discard(id) }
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
