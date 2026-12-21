import ComposableArchitecture
import Foundation
import IssueReporting
import NativeArchives

/// One archive's inspector window: what's inside it, as a map, while its entries stream in.
///
/// The state holds intent and lifecycle only: the phase, the focus folder, the selection, how the map is colored.
/// The archive's contents (up to hundreds of thousands of entries) live in the ``ArchiveInspector``'s document, read
/// off the main actor and drawn from immutable snapshots, never in this state: nothing here changes per entry or per
/// frame while an archive streams in.
///
/// - Mounting starts reading the archive's catalog (a `run`, cancelled when the window closes); a password or key it
///   needs is asked for in the window, and submitting reads again.
/// - The map zooms continuously (its transform is the view's own); the folder it settles on is the focus, which the
///   breadcrumb, legend, and outline follow. Explicit zooms (a double-click, the breadcrumb, a search) ask the map to
///   fit the folder (`fitGeneration`).
/// - Extracting posts ``ExtractionRequested`` for the app (``Archiver``), which expands the selection as any other
///   expansion: its row, alerts, and reveal.
@Feature public struct Inspector {
    public struct State: Identifiable {
        public let id: UUID
        public let archive: URL
        /// Increments with every read (a new credential reads again): the read's `run` id.
        public var attempt = 0
        public var colorBy = ColorBy.type
        public var credentialRequest: CredentialRequest?
        public var credentialText = ""
        public var credentials = ArchiveCredentials()
        /// Changes with every explicit zoom: the map animates to fit the focus folder.
        public var fitGeneration = 0
        /// The map is zoomed in past where it opened (whatever its focus).
        public var isMapMagnified = false
        /// The family (a ``MapFill`` type family) the legend isolates.
        public var isolatedFill: UInt8?
        /// The outline of the archive beside the map.
        public var isOutlineVisible = false
        /// The window has been seen (it alone, or its tab selected): reading waits for it, so of archives inspected
        /// together only the tab in front reads at first, and each other one when it's first shown.
        public var isShown = false
        public var phase = Phase.reading
        /// Changes with every ⌘F: the search field takes the keyboard (focus is the view's to give).
        public var searchFocusRequest = 0
        /// The search field's text.
        public var searchText = ""
        /// The zoom a search started from, and the one it showed its matches in: clearing the search goes back, unless
        /// the person zoomed elsewhere since.
        public var searchZoom: SearchZoom?
        /// The selected nodes, each standing for everything under it.
        public var selection: Set<Int32> = []
        /// The focus folder: the one the map was zoomed to or settled on; `nil`: where it opens
        /// (``MapLayout/displayRoot(_:from:)``).
        public var zoom: Int32?

        public init(id: UUID, archive: URL, isShown: Bool = false) {
            self.id = id
            self.archive = archive
            self.isShown = isShown
        }

        public var name: String { archive.lastPathComponent }

        /// Extraction waits for the whole catalog: a selection's entries aren't all known before.
        public var canExtract: Bool { phase == .read }

        /// What's searched for: the field's text without surrounding spaces.
        public var query: String { searchText.trimmingCharacters(in: .whitespaces) }
    }

    public struct SearchZoom: Equatable, Sendable {
        public var before: Int32?
        public var shown: Int32?

        public init(before: Int32?, shown: Int32?) {
            self.before = before
            self.shown = shown
        }
    }

    public enum Phase: Equatable, Sendable {
        case reading
        /// Every entry read.
        case read
        /// Reading failed: what was read before stays browsable.
        case failed(String)
    }

    public enum ColorBy: String, CaseIterable, Sendable {
        case type
        case compression
    }

    public enum Action {
        /// ←/→/↑/↓ on the map: the item it moved to (found on the map's layout) is the selection.
        case arrowKeyPressed(selecting: Int32)
        /// A folder in the breadcrumb (`nil`: where the map opened).
        case breadcrumbTapped(Int32?)
        case closeButtonTapped
        case credentialSubmitButtonTapped
        /// The toolbar's Enclosing Folder button (⌘↑): back to where the map opened.
        case enclosingFolderButtonTapped
        /// Escape on the map: nothing selected.
        case escapeKeyPressed
        /// Extract the selection, or everything when nothing's selected.
        case extractButtonTapped
        /// A context menu's Extract: these items (the one under the pointer, or the list's clicked rows), whatever's
        /// selected.
        case extractItemsTapped([Int32])
        /// ⌘F: to the search field.
        case findShortcutPressed
        /// The map settled on a folder (`nil`: where it opens) after a scroll, pinch, or pan: no fit, the selection kept.
        case focusChanged(Int32?)
        /// An outline folder's chevron, its VoiceOver action, or →/← on its row: opened or closed, with `root` the zoom
        /// root it's remembered under.
        case folderDisclosureToggled(Int32, isExpanded: Bool, root: Int32)
        /// A click on an item on the map: it alone, or (⌘) in or out of the selection, or (⇧) added to it.
        case itemClicked(Int32, ClickModifiers)
        /// A file: extract it. A folder: zoom into it.
        case itemDoubleClicked(Int32, isFolder: Bool)
        /// A legend entry: only that kind shown on the map, or (again) all of them.
        case legendEntryTapped(UInt8)
        /// A click on the map where there's no item: nothing selected, unless ⌘ or ⇧ was held.
        case mapBackgroundClicked(ClickModifiers)
        /// A drag's rectangle on the map: the items it touches, alone or (⌘ or ⇧) added to the selection.
        case marqueeDragged([Int32], ClickModifiers)
        case readingFinished(InspectionOutcome)
        /// The search field emptied: back to where the search started.
        case searchCleared
        /// A search's scan caught up: its matches are shown.
        case searchFinished(SearchSummary)
        /// Return in the search field: every match selected.
        case searchSubmitted
        /// Edit › Select All (⌘A): every item in the folder shown.
        case selectAllChosen(folder: Int32)
        /// ⇧-click: the run from the last item clicked to this one, added to the selection.
        case shiftClicked(SiblingRun)
        /// The context menu's Show in Outline: the item's folder shown, the item selected, the outline open.
        case showInOutlineTapped(Int32, folder: Int32)
        /// The outline's Show on Map (its context menu, or a “N more items” row): the folder shown on the map.
        case showOnMapTapped(Int32)
        /// A “N smaller items” rectangle: its run selected.
        case smallItemsClicked(SiblingRun)
        /// The window came into view (its tab selected, or shown on its own): reading starts, the first time.
        case windowBecameVisible
        /// The map's Zoom In (its context menu, or a folder's VoiceOver action): the folder shown on its own.
        case zoomInTapped(Int32)
    }

    /// The modifier keys held for a click on the map.
    public struct ClickModifiers: OptionSet, Sendable {
        public let rawValue: UInt8

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }

        public static let command = ClickModifiers(rawValue: 1 << 0)
        public static let shift = ClickModifiers(rawValue: 1 << 1)
    }

    @FeatureEnvironment(\.archiveInspector) var archiveInspector
    @FeatureEnvironment(\.continuousClock) var clock

    public init() {}

    public var body: some Feature {
        Update { state, action in
            switch action {
            case let .arrowKeyPressed(node):
                state.selection = [node]

            case let .breadcrumbTapped(node):
                zoom(to: node, in: &state)

            case .closeButtonTapped:
                let id = state.id
                store.addTask {
                    try store.post(key: InspectorClosed.self, value: id)
                }

            case .credentialSubmitButtonTapped:
                guard let request = state.credentialRequest, !state.credentialText.isEmpty else { return }
                state.credentials[request.kind] = state.credentialText
                state.credentialRequest = nil
                state.credentialText = ""
                state.phase = .reading
                // The tree starts over: nodes chosen in the last one name nothing yet. (A search stays: the document
                // matches the new tree's nodes as they arrive.)
                state.zoom = nil
                state.fitGeneration += 1
                state.selection = []
                state.searchZoom = nil
                state.attempt += 1

            case .enclosingFolderButtonTapped:
                zoom(to: nil, in: &state)

            case .escapeKeyPressed:
                state.selection = []

            case .extractButtonTapped:
                extract(Array(state.selection), from: state)

            case let .extractItemsTapped(nodes):
                guard !nodes.isEmpty else { return }
                extract(nodes, from: state)

            case .findShortcutPressed:
                state.searchFocusRequest += 1

            case let .focusChanged(node):
                state.zoom = node

            case let .folderDisclosureToggled(folder, isExpanded, root):
                archiveInspector.setExpanded(of: state.id, folder: folder, isExpanded: isExpanded, root: root)

            case let .itemClicked(node, modifiers):
                if modifiers.contains(.command) {
                    if state.selection.contains(node) { state.selection.remove(node) } else { state.selection.insert(node) }
                } else if modifiers.contains(.shift) {
                    state.selection.insert(node)
                } else {
                    state.selection = [node]
                }

            case let .itemDoubleClicked(node, isFolder):
                if isFolder {
                    state.zoom = node
                    state.fitGeneration += 1
                    state.selection = []
                } else {
                    extract([node], from: state)
                }

            case let .legendEntryTapped(fill):
                state.isolatedFill = state.isolatedFill == fill ? nil : fill

            case let .mapBackgroundClicked(modifiers):
                if modifiers.isEmpty { state.selection = [] }

            case let .marqueeDragged(nodes, modifiers):
                state.selection = modifiers.isEmpty ? Set(nodes) : state.selection.union(nodes)

            case let .readingFinished(outcome):
                switch outcome {
                case .read:
                    state.phase = .read
                case let .failed(message):
                    state.phase = .failed(message)
                case let .needsCredential(request):
                    state.credentialRequest = request
                    state.credentialText = ""
                case .cancelled:
                    break
                }

            case .searchCleared:
                guard let searchZoom = state.searchZoom else { return }
                state.searchZoom = nil
                // Back where it started, keeping what's selected, unless the person zoomed elsewhere meanwhile.
                if state.zoom == searchZoom.shown {
                    state.zoom = searchZoom.before
                    state.fitGeneration += 1
                }

            case let .searchFinished(summary):
                // A summary for text since changed: that query's run was cancelled before it could send, but be sure.
                guard summary.query == state.query else { return }
                // Remembered when a search starts, not each time it's refined.
                if state.searchZoom == nil { state.searchZoom = SearchZoom(before: state.zoom, shown: nil) }
                if summary.matches > 0, let folder = summary.folder, state.zoom != folder {
                    // The map animates down to the matches.
                    state.zoom = folder
                    state.fitGeneration += 1
                    state.selection = []
                }
                let shown = state.zoom
                state.searchZoom?.shown = shown

            case .searchSubmitted:
                guard !state.query.isEmpty else { return }
                let id = state.id
                store.addTask {
                    let matches = await archiveInspector.matches(of: id)
                    try store.modify { $0.selection = Set(matches) }
                }

            case let .selectAllChosen(folder):
                select(SiblingRun(folder: folder), adding: false, in: state)

            case let .shiftClicked(run):
                select(run, adding: true, in: state)

            case let .showInOutlineTapped(node, folder):
                state.zoom = folder
                state.fitGeneration += 1
                state.selection = [node]
                state.isOutlineVisible = true

            case let .showOnMapTapped(folder), let .zoomInTapped(folder):
                zoom(to: folder, in: &state)

            case let .smallItemsClicked(run):
                select(run, adding: false, in: state)

            case .windowBecameVisible:
                // Once read, or reading, it stays so: switching away from the tab doesn't stop it.
                if !state.isShown { state.isShown = true }
            }
        }
        .onChange(of: ViewKey(zoom: store.zoom, colorBy: store.colorBy)) { _, key, state in
            archiveInspector.setView(of: state.id, zoom: key.zoom, colorBy: key.colorBy)
        }
        // The toolbar's toggle, ⌘L, Show in Outline, and dragging the sidebar's edge all change the state: the
        // document lists the outline only while it's shown.
        .onChange(of: store.isOutlineVisible) { _, isVisible, state in
            archiveInspector.setWantsOutline(of: state.id, isVisible)
        }
        // User-initiated: the person opened it and is watching it fill (inherited priority would leave a walk of
        // Xcode's archive on the efficiency cores). Not before the window is seen: a tab behind others waits.
        .run(id: ReadKey(attempt: store.attempt, isShown: store.isShown), priority: .userInitiated) {
            guard store.isShown else { return }
            try await read()
        }
        // Restarted by typing: the wait is the debounce (a newer query cancels it), then the document's scan.
        .run(id: store.query) {
            try await search()
        }
    }

    /// On the store's actor, as the run that calls it (the clock's sleep is deterministic only there in tests).
    private nonisolated(nonsending) func search() async throws {
        let id = store.id
        let query = store.query
        guard !query.isEmpty else {
            // Emptied after a search (not at mount, or before one finished): the document drops it.
            guard store.searchZoom != nil else { return }
            _ = await archiveInspector.search(of: id, for: "")
            try store.send(.searchCleared)
            return
        }
        try await clock.sleep(for: Self.searchDelay)
        guard let summary = await archiveInspector.search(of: id, for: query) else { return }
        try store.send(.searchFinished(summary))
    }

    /// How long typing pauses before the archive is searched.
    public static let searchDelay = Duration.milliseconds(150)

    /// When reading starts again: another attempt (with credentials), or the window first seen.
    private struct ReadKey: Hashable {
        var attempt: Int
        var isShown: Bool
    }

    /// What the document lays out: a change of either is a new layout.
    private struct ViewKey: Equatable {
        var zoom: Int32?
        var colorBy: ColorBy
    }

    /// Reads the archive's catalog into the document, with the credentials entered so far.
    private func read() async throws {
        let id = store.id
        let archive = store.archive
        let credentials = store.credentials
        let outcome = await archiveInspector.read(archive, id: id, credentials: credentials)
        try store.send(.readingFinished(outcome))
    }

    /// Zooms the map to `folder` (`nil`: where it opens). Fits even when it's the focus already: the map may have been
    /// scrolled or zoomed away from it. Another folder clears the selection.
    private func zoom(to folder: Int32?, in state: inout State) {
        if state.zoom != folder { state.selection = [] }
        state.zoom = folder
        state.fitGeneration += 1
    }

    /// Asks the app to expand `nodes` (everything when empty), as the document resolves them to entries.
    private func extract(_ nodes: [Int32], from state: State) {
        guard state.canExtract else { return }
        let id = state.id
        let archive = state.archive
        let credentials = state.credentials
        store.addTask {
            let selection = await archiveInspector.extraction(of: id, nodes: nodes)
            try store.post(key: ExtractionRequested.self, value: ExtractionRequest(archive: archive, credentials: credentials, selection: selection))
        }
    }

    /// Selects `run`'s items (some may be too small to draw), as the document resolves them from the tree.
    private func select(_ run: SiblingRun, adding: Bool, in state: State) {
        let id = state.id
        let fit = state.fitGeneration
        store.addTask {
            let nodes = await archiveInspector.nodes(of: id, in: run)
            try store.modify { state in
                // Zoomed to another folder since (which clears the selection): these belong to the last one.
                guard state.fitGeneration == fit else { return }
                state.selection = adding ? state.selection.union(nodes) : Set(nodes)
            }
        }
    }
}

/// Consecutive children of a folder, in archive order: from `first` through `last` (either way round), the folder's
/// first or last child where one is `nil`.
public struct SiblingRun: Hashable, Sendable {
    public var folder: Int32
    public var first: Int32?
    public var last: Int32?

    public init(folder: Int32, first: Int32? = nil, last: Int32? = nil) {
        self.folder = folder
        self.first = first
        self.last = last
    }
}

public extension Inspector.State.DebugSnapshot {
    /// A new inspector's snapshot, for tests' expectations. (The snapshot macro gives the struct only its memberwise
    /// initializer, which is internal.)
    init(id: UUID, archive: URL, isShown: Bool = false) {
        self.init(id: id, archive: archive, attempt: 0, colorBy: .type, credentialRequest: nil, credentialText: "", credentials: ArchiveCredentials(), fitGeneration: 0, isMapMagnified: false, isolatedFill: nil, isOutlineVisible: false, isShown: isShown, phase: .reading, searchFocusRequest: 0, searchText: "", searchZoom: nil, selection: [], zoom: nil)
    }
}

/// The inspector asks the app to expand part (or all) of its archive.
public enum ExtractionRequested: FeatureEventKey {
    public typealias Value = ExtractionRequest
}

public struct ExtractionRequest: Equatable, Sendable {
    public var archive: URL
    /// What the inspector opened it with, so the expansion doesn't ask again.
    public var credentials: ArchiveCredentials
    /// `nil`: all of it.
    public var selection: ExpansionSelection?
}

/// The inspector's window was closed.
public enum InspectorClosed: FeatureEventKey {
    public typealias Value = UUID
}

// MARK: - The reader

/// How reading an archive's catalog ended.
public enum InspectionOutcome: Equatable, Sendable {
    case read
    /// What was read before the failure stays in the document.
    case failed(String)
    case cancelled
    case needsCredential(CredentialRequest)
}

/// Reads archives' catalogs into documents the inspector's views draw: the boundary between the feature and the
/// archive libraries, so tests control it.
public protocol ArchiveInspector: Sendable {
    /// Reads `archive`'s catalog into the document `id` (made if it's new), returning when the walk ends.
    func read(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> InspectionOutcome
    /// Lays document `id` out from `zoom` (`nil`: where it opens), colored by `colorBy`.
    func setView(of id: UUID, zoom: Int32?, colorBy: Inspector.ColorBy)
    /// Whether document `id` lists its outline (only while it's shown).
    func setWantsOutline(of id: UUID, _ wantsOutline: Bool)
    /// Opens or closes `folder` in document `id`'s outline, remembered under the zoom root `root`.
    func setExpanded(of id: UUID, folder: Int32, isExpanded: Bool, root: Int32)
    /// What expanding `nodes` of document `id` takes (`nil`: everything).
    func extraction(of id: UUID, nodes: [Int32]) async -> ExpansionSelection?
    /// The nodes of `run` in document `id` (none when its ends aren't children of its folder).
    func nodes(of id: UUID, in run: SiblingRun) async -> [Int32]
    /// Searches document `id` for nodes whose names contain `query`, replacing any search before (an empty query: no
    /// search). Returns once every node so far has been matched; `nil` when a newer search replaced it, or for none.
    func search(of id: UUID, for query: String) async -> SearchSummary?
    /// The fewest nodes covering every match of document `id`'s search.
    func matches(of id: UUID) async -> [Int32]
    /// Drops document `id` (its window closed).
    func close(_ id: UUID)
}

public extension FeatureEnvironmentValues {
    @FeatureEnvironmentEntry(
        liveValue: LiveArchiveInspector.shared,
        previewValue: UnimplementedArchiveInspector()
    )
    var archiveInspector: any ArchiveInspector = UnimplementedArchiveInspector()
}

struct UnimplementedArchiveInspector: ArchiveInspector {
    func read(_ archive: URL, id: UUID, credentials: ArchiveCredentials) async -> InspectionOutcome {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
        return .failed("unimplemented")
    }

    func setView(of id: UUID, zoom: Int32?, colorBy: Inspector.ColorBy) {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
    }

    func setWantsOutline(of id: UUID, _ wantsOutline: Bool) {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
    }

    func setExpanded(of id: UUID, folder: Int32, isExpanded: Bool, root: Int32) {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
    }

    func extraction(of id: UUID, nodes: [Int32]) async -> ExpansionSelection? {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
        return nil
    }

    func nodes(of id: UUID, in run: SiblingRun) async -> [Int32] {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
        return []
    }

    func search(of id: UUID, for query: String) async -> SearchSummary? {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
        return nil
    }

    func matches(of id: UUID) async -> [Int32] {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
        return []
    }

    func close(_ id: UUID) {
        reportIssue("UnimplementedArchiveInspector.\(#function)")
    }
}
