import AppKit
import ComposableArchitecture
import NativeArchives
import SwiftUI

// The inspector's window: breadcrumb, map (with the outline beside it when shown), search, status line, and legend.
//
// What streams in at 30 Hz (the snapshot, totals, shares) is read only by the small views that show it, each its own
// struct reading the model, so a new snapshot re-evaluates the map pane and the status line, not the window. The
// window's own body reads the feature's state, which changes only on what the person does.

struct InspectorView: View {
    @Bindable var store: StoreOf<Inspector>
    let document: InspectorDocument
    /// The inspector's (the store's own `id` is the store's).
    let id: UUID
    /// The Finder asks for a dragged row's item: for the app, which outlives this window.
    let promised: @MainActor @Sendable (ItemPromise) -> Void

    var body: some View {
        Group {
            if let request = store.credentialRequest {
                CredentialPrompt(
                    name: store.name, request: request, text: $store.credentialText,
                    submitTitle: .inspectorCredentialButton,
                    cancel: { store.send(.closeButtonTapped) }, submit: { store.send(.credentialSubmitButtonTapped) }
                )
                .frame(maxWidth: 420)
                .padding(Spacing.window)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // The outline is the window's sidebar: it slides in and out, and the person sizes it.
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    InspectorOutline(store: store, document: document, id: id, promised: promised)
                        .navigationSplitViewColumnWidth(min: 200, ideal: 300, max: 520)
                        // The toolbar's Outline toggle (⌘L, showing whether it's open) is the sidebar's: the split
                        // view's own would be a second. Removed from the sidebar's view, where the split view reads it
                        // (on the split view itself it stayed, measured).
                        .toolbar(removing: .sidebarToggle)
                } detail: {
                    VStack(spacing: 0) {
                        InspectorBreadcrumb(model: document.model) { store.send(.breadcrumbTapped($0)) }
                            .padding(.horizontal, Spacing.standard)
                            .padding(.vertical, Spacing.related)
                        Divider()
                        MapPane(store: store, document: document)
                        Divider()
                        InspectorStatusLine(model: document.model, phase: store.phase)
                            .padding(.horizontal, Spacing.standard)
                            .padding(.vertical, Spacing.related)
                        InspectorLegend(model: document.model, colorBy: store.colorBy, isolatedFill: store.isolatedFill) {
                            store.send(.legendEntryTapped($0))
                        }
                        .padding(.horizontal, Spacing.standard)
                        .padding(.bottom, Spacing.compact)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    store.send(.enclosingFolderButtonTapped)
                } label: {
                    Label(.inspectorEnclosingFolder, systemImage: "chevron.up")
                }
                .help(Text(.inspectorEnclosingFolderHelp))
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(store.zoom == nil && !store.isMapMagnified)
                .accessibilityIdentifier(AccessibilityID.Inspector.enclosingFolder)
            }
            ToolbarItem {
                Picker(selection: $store.colorBy) {
                    Text(.inspectorColorByKind).tag(Inspector.ColorBy.type)
                    Text(.inspectorColorByCompression).tag(Inspector.ColorBy.compression)
                } label: {
                    Text(.inspectorColorBy)
                }
                .pickerStyle(.segmented)
                .help(Text(.inspectorColorByHelp))
            }
            ToolbarItem(placement: .navigation) {
                Toggle(isOn: $store.isOutlineVisible) {
                    Label(.inspectorOutline, systemImage: "sidebar.leading")
                }
                .keyboardShortcut("l")
                .help(Text(.inspectorOutlineHelp))
                .accessibilityIdentifier(AccessibilityID.Inspector.outlineToggle)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    store.send(.extractButtonTapped)
                } label: {
                    // A text-only toolbar item gets no inset of its own in the glass capsule: the title touched its
                    // ends.
                    Text(extractTitle)
                        .padding(.horizontal, Spacing.compact)
                }
                .keyboardShortcut("e")
                .disabled(!store.canExtract)
                .help(extractHelp)
                .accessibilityIdentifier(AccessibilityID.Inspector.extract)
            }
        }
        .searchable(text: $store.searchText, placement: .toolbar, prompt: Text(.inspectorSearchPrompt))
        .searchFocused($isSearchFocused)
        .onSubmit(of: .search) {
            store.send(.searchSubmitted)
        }
        .background {
            // ⌘F: to the search field.
            Button(.inspectorFind) {
                store.send(.findShortcutPressed)
            }
            .keyboardShortcut("f")
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .alert(previewAlertTitle, isPresented: $store.isAskingToPreview) {
            Button(.previewAlertButton) { store.send(.previewAllowed) }
            Button(.credentialCancel, role: .cancel) { store.send(.previewClosed) }
        } message: {
            Text(.previewAlertMessage(size: Int64(store.preview?.item.bytesToDecode ?? 0).formatted(.byteCount(style: .file))))
        }
        .overlay(alignment: .bottomTrailing) {
            if FrameProbe.isEnabled { FrameProbe() }
        }
        .onChange(of: store.searchFocusRequest) {
            isSearchFocused = true
        }
        .onChange(of: store.isOutlineVisible, initial: true) { _, isVisible in
            // The toggle, ⌘L, and Show in Outline all change the feature's state: the sidebar follows, animated.
            let visibility: NavigationSplitViewVisibility = isVisible ? .all : .detailOnly
            guard columnVisibility != visibility else { return }
            withAnimation(Motion.standard.animation(reducingMotion: reducesMotion)) { columnVisibility = visibility }
        }
        .onChange(of: columnVisibility) { _, visibility in
            // The person collapsed the sidebar by dragging its edge (or the split view showed it): the feature follows.
            let isVisible = visibility != .detailOnly
            if isVisible != store.isOutlineVisible { $store.isOutlineVisible.wrappedValue = isVisible }
        }
        // The data colors in HDR when the setting says so (`enableHDRIfNecessary`): the map, the legend's swatches,
        // and the outline's icons, given the headroom here.
        .environment(\.usesHDRColors, usesHDRColors)
        .allowedDynamicRange(usesHDRColors ? .high : nil)
    }

    @AppStorage(MapPalette.usesHDRKey) private var usesHDRColors = false
    @FocusState private var isSearchFocused: Bool
    /// The sidebar's visibility, following the feature's `isOutlineVisible` (the split view needs a binding it can
    /// animate and change itself).
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var previewAlertTitle: Text {
        Text(.previewAlertTitle(name: store.preview?.item.name ?? ""))
    }

    private var extractTitle: LocalizedStringResource {
        switch store.selection.count {
        case 0: .inspectorExtractAll
        case 1: .inspectorExtractItem
        case let count: .inspectorExtractItems(count: count)
        }
    }

    private var extractHelp: Text {
        store.canExtract ? Text(.inspectorExtractHelp) : Text(.inspectorExtractUnavailableHelp)
    }
}

// MARK: - Frame probe

/// For measuring frames (`Tools/frames`, launched with `-FrameProbe YES`): a 2-point square that changes every display
/// frame, so the window draws at the display's rate and a frame the map's work delays shows as a gap in AppKit's update
/// cycles. (An idle window draws nothing, and the map alone draws only when a snapshot lands.) Off unless asked for.
private struct FrameProbe: View {
    static let isEnabled = UserDefaults.standard.bool(forKey: "FrameProbe")

    var body: some View {
        TimelineView(.animation) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Rectangle()
                .fill(.primary.opacity(0.02 + 0.02 * phase))
                .frame(width: 2, height: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Breadcrumb

/// The zoom root's path from the archive's top: each folder a button that zooms there.
private struct InspectorBreadcrumb: View {
    let model: InspectorModel
    let zoom: (Int32?) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.text) {
                ForEach(model.breadcrumb) { crumb in
                    if crumb.id != model.breadcrumb.first?.id {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Button(crumb.name) { zoom(crumb.node) }
                        .buttonStyle(.plain)
                        .textRole(crumb.id == model.breadcrumb.last?.id ? .body : .secondary)
                        .lineLimit(1)
                }
            }
        }
        .scrollIndicators(.never)
        .frame(height: 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.inspectorPath))
    }
}

// MARK: - Status line

private struct InspectorStatusLine: View {
    let model: InspectorModel
    let phase: Inspector.Phase

    var body: some View {
        HStack(spacing: Spacing.standard) {
            if case let .failed(message) = phase {
                StatusNote(.critical, Text(verbatim: message))
            } else {
                counts
                if let matches = model.matchCount {
                    Text(.inspectorMatches(count: matches))
                        .textRole(.numeric)
                }
                if let problem = model.problem {
                    StatusNote(.warning, Text(verbatim: problem))
                        .lineLimit(1)
                        .help(Text(verbatim: problem))
                }
            }
            Spacer()
            // On the trailing side, so the counts line up with the legend below them; its place is kept when reading
            // ends (hidden, not removed), so the line doesn't re-lay out in the frame the read finishes in.
            ProgressView()
                .controlSize(.small)
                .opacity(phase == .reading ? 1 : 0)
                .accessibilityHidden(phase != .reading)
            let grouped = model.snapshot.aggregatedEntries
            Text(.inspectorGroupedItems(count: grouped))
                .textRole(.numeric)
                .opacity(grouped > 0 ? 1 : 0)
                .accessibilityHidden(grouped == 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(AccessibilityID.Inspector.status)
    }

    private var counts: some View {
        let totals = model.totals
        let size = Int64(totals.bytes).formatted(.byteCount(style: .file))
        return Group {
            if let expected = totals.expectedBytes, !totals.isComplete {
                Text(.inspectorItemsOfTotal(items: totals.entries, size: size, total: Int64(expected).formatted(.byteCount(style: .file))))
            } else {
                Text(.inspectorItemsSize(items: totals.entries, size: size))
            }
        }
        .textRole(.numeric)
    }
}

// MARK: - Legend

/// Every fill's share of the zoom root, largest first; clicking one isolates it on the map (again: all of them).
private struct InspectorLegend: View {
    let model: InspectorModel
    let colorBy: Inspector.ColorBy
    let isolatedFill: UInt8?
    let tapped: (UInt8) -> Void

    var body: some View {
        let total = max(1, model.shares.reduce(0) { $0 + $1.bytes })
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.standard) {
                ForEach(model.shares) { share in
                    Button {
                        tapped(share.fill)
                    } label: {
                        HStack(spacing: Spacing.text) {
                            RoundedRectangle(cornerRadius: Radius.small)
                                .fill(MapPalette.color(Int(share.fill)))
                                .frame(width: 12, height: 12)
                            Text(Self.name(of: share.fill))
                                .textRole(.secondary)
                            Text(Double(share.bytes) / Double(total), format: .percent.precision(.fractionLength(0)))
                                .textRole(.numeric)
                        }
                        .opacity(isolatedFill == nil || isolatedFill == share.fill ? 1 : 0.45)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isolatedFill == share.fill ? .isSelected : [])
                    .help(Text(.legendIsolateHelp))
                }
            }
        }
        .scrollIndicators(.never)
        .animation(Motion.quick, value: isolatedFill)
    }

    static func name(of fill: UInt8) -> LocalizedStringResource {
        if Int(fill) < TypeFamily.allCases.count { return TypeFamily.allCases[Int(fill)].name }
        switch fill {
        case MapFill.aggregate:
            return .legendUnknownCompression
        case MapFill.folder, MapFill.pending:
            return .legendOther
        default:
            let bounds = [0, 15, 30, 45, 60, 75, 95]
            let bucket = Int(fill - MapFill.firstCompression)
            if bucket >= bounds.count - 1 {
                return .legendStored
            }
            return .legendCompressionRange(low: bounds[bucket], high: bounds[bucket + 1])
        }
    }
}

// MARK: - Outline

/// The archive as an outline sharing the map's selection: the full, accessible form of what the map shows. Folders
/// open with their chevron or →/←; the zoom root and its folders are open while it is shown; searching lists only
/// matches and what holds them. Rows come from the document (at most a few thousand, rebuilt at most 4 times a second
/// while reading).
private struct InspectorOutline: View {
    @Bindable var store: StoreOf<Inspector>
    let document: InspectorDocument
    let id: UUID
    let promised: @MainActor @Sendable (ItemPromise) -> Void

    /// Where the rows are, for dragging them.
    @State private var anchors = OutlineRowAnchors()
    /// The row last scrolled to: a target is revealed once, not again whenever the rows are rebuilt.
    @State private var revealed: Int32?

    var body: some View {
        let model = document.model
        let rows = model.outline.rows
        // The zoom root (changes with the zoom; the snapshot changes 30 times a second, so it isn't read here).
        let root = model.breadcrumb.last?.node ?? ArchiveTree.root
        let isSearching = model.matchCount != nil
        ScrollViewReader { proxy in
            List(rows, selection: selection) { row in
                OutlineRowView(row: row, isSearching: isSearching) {
                    store.send(.folderDisclosureToggled(row.id, isExpanded: !$0, root: root))
                } showOnMap: { folder in
                    store.send(.showOnMapTapped(folder))
                }
                .background { OutlineRowAnchor(node: row.id, anchors: anchors) }
            }
            .background {
                OutlineDragReader(
                    anchors: anchors, canDrag: store.canExtract, inspector: id, rows: rows, selection: store.selection,
                    select: { $store.selection.wrappedValue = [$0] }, promised: promised
                )
            }
            .contextMenu(forSelectionType: Int32.self) { nodes in
                menu(for: nodes.filter { $0 >= 0 }, rows: rows)
            } primaryAction: { nodes in
                guard nodes.count == 1, let node = nodes.first, let row = rows.first(where: { $0.id == node }) else { return }
                store.send(.itemDoubleClicked(node, isFolder: row.isFolder))
            }
            .accessibilityIdentifier(AccessibilityID.Inspector.outline)
            .onKeyPress(.space) { spaceKeyPressed() }
            .onKeyPress(.rightArrow) { open(true, rows: rows, root: root) }
            .onKeyPress(.leftArrow) { open(false, rows: rows, root: root) }
            // The item selected elsewhere (Show in Outline, the arrows on the map), or the folder zoomed to, once its
            // row is here: rows come after the zoom, from the next layout.
            .onChange(of: RevealKey(target: store.selection.count == 1 ? store.selection.first : root, generation: model.outline.generation), initial: true) { _, key in
                guard let target = key.target, target != revealed, rows.contains(where: { $0.id == target }) else { return }
                revealed = target
                proxy.scrollTo(target)
            }
        }
    }

    private struct RevealKey: Equatable {
        var target: Int32?
        var generation: Int
    }

    /// The map's selection; a "more" row (no node) is never part of it.
    private var selection: Binding<Set<Int32>> {
        Binding {
            store.selection
        } set: { nodes in
            $store.selection.wrappedValue = nodes.filter { $0 >= 0 }
        }
    }

    @ViewBuilder
    private func menu(for nodes: Set<Int32>, rows: [OutlineRow]) -> some View {
        if !nodes.isEmpty {
            Button(.extract) {
                // The menu's items: the selection when a selected row was clicked, else the row clicked alone.
                store.send(.extractItemsTapped(Array(nodes)))
            }
            .disabled(!store.canExtract)
            Button(.quickLook) {
                store.send(.quickLookTapped(Array(nodes)))
            }
            // A folder has no contents to show.
            .disabled(!store.canExtract || !rows.contains { nodes.contains($0.id) && !$0.isFolder })
            if nodes.count == 1, let node = nodes.first, rows.first(where: { $0.id == node })?.isFolder == true {
                Button(.outlineShowOnMap) {
                    store.send(.showOnMapTapped(node))
                }
            }
        }
    }

    /// Space: the selected files previewed, as in the Finder.
    private func spaceKeyPressed() -> KeyPress.Result {
        guard !store.selection.isEmpty else { return .ignored }
        store.send(.spaceKeyPressed)
        return .handled
    }

    /// →/←: opens or closes the one selected folder.
    private func open(_ isExpanded: Bool, rows: [OutlineRow], root: Int32) -> KeyPress.Result {
        guard document.model.matchCount == nil, store.selection.count == 1, let node = store.selection.first,
              let row = rows.first(where: { $0.id == node }), case let .item(isFolder, wasExpanded, hasChildren) = row.kind,
              isFolder, hasChildren, wasExpanded != isExpanded else { return .ignored }
        store.send(.folderDisclosureToggled(node, isExpanded: isExpanded, root: root))
        return .handled
    }
}

struct OutlineRowView: View {
    static let chevronWidth: CGFloat = 12
    /// A level's.
    static let indentation: CGFloat = 14

    let row: OutlineRow
    let isSearching: Bool
    /// Called with whether the folder was open.
    let toggle: (Bool) -> Void
    let showOnMap: (Int32) -> Void

    var body: some View {
        HStack(spacing: Spacing.text) {
            switch row.kind {
            case let .item(isFolder, isExpanded, hasChildren):
                disclosure(isFolder && hasChildren, isExpanded: isExpanded)
                Image(systemName: isFolder ? "folder.fill" : "doc.fill")
                    .foregroundStyle(MapPalette.color(Int(row.fill)))
                    .accessibilityHidden(true)
                Text(verbatim: row.name)
                    .fontWeight(row.isMatch ? .semibold : nil)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Spacing.compact)
                Text(Int64(row.bytes), format: .byteCount(style: .file))
                    .textRole(.numeric)
            case let .more(folder):
                disclosure(false, isExpanded: false)
                Button {
                    showOnMap(folder)
                } label: {
                    Text(.outlineMoreItems(count: row.count))
                }
                .buttonStyle(.link)
                .help(Text(.outlineShowFolderOnMap))
                Spacer()
            }
        }
        .padding(.leading, CGFloat(row.depth) * Self.indentation)
        .selectionDisabled(row.id < 0)
        // One element per row, its text said explicitly: combined, the chevron button left the row with no label or
        // value at all (VoiceOver read nothing; found by the UI tests). The chevron and the "more" link are actions.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(accessibilitySize)
        .accessibilityActions {
            switch row.kind {
            case let .item(isFolder, isExpanded, hasChildren) where isFolder && hasChildren && !isSearching:
                Button(isExpanded ? .outlineCollapse : .outlineExpand) {
                    toggle(isExpanded)
                }
            case let .more(folder):
                Button(.outlineShowFolderOnMap) {
                    showOnMap(folder)
                }
            default:
                EmptyView()
            }
        }
    }

    private var accessibilityName: Text {
        switch row.kind {
        case .item: Text(verbatim: row.name)
        case .more: Text(.outlineMoreItems(count: row.count))
        }
    }

    private var accessibilitySize: Text {
        switch row.kind {
        case .item: Text(Int64(row.bytes), format: .byteCount(style: .file))
        case .more: Text(verbatim: "")
        }
    }

    /// The chevron (a fixed-width space where there's none, so names line up).
    @ViewBuilder
    private func disclosure(_ isShown: Bool, isExpanded: Bool) -> some View {
        if isShown {
            Button {
                toggle(isExpanded)
            } label: {
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: Self.chevronWidth)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            // Searching opens every folder holding a match.
            .disabled(isSearching)
            .accessibilityLabel(Text(isExpanded ? .outlineCollapse : .outlineExpand))
        } else {
            Color.clear.frame(width: Self.chevronWidth, height: 1)
        }
    }
}
