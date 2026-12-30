import CoreGraphics
import Foundation
import NativeArchives
import Observation
import os
import Synchronization

// One inspector's archive: its tree (built from the catalog feed's batches off the main actor), its map layouts, its
// outline's rows, its search, and the main-actor model the views draw. The tree is only touched under the document's
// content lock, off the main actor; the main actor sees immutable snapshots, published at most
// `InspectorDocument.publishInterval` apart while reading. (Unwrap/DESIGN.md, "The inspector: data, extraction,
// outline, search", and "Performance rules for UI".)

/// What the views draw: the map's snapshot and the few derived values the window shows. Replaced whole by the
/// document; nothing here reads the tree.
@MainActor @Observable
final class InspectorModel {
    private(set) var snapshot = MapSnapshot.empty
    /// The focus folder's ancestors and itself, from the archive's top level.
    private(set) var breadcrumb: [Crumb] = []
    /// The outline's rows (built only while it's shown).
    private(set) var outline = OutlineRows()
    /// Bytes of each fill under the focus folder, largest first: the legend.
    private(set) var shares: [Share] = []
    private(set) var totals = Totals()
    /// How many nodes match the search (`nil`: no search).
    private(set) var matchCount: Int?
    /// What's wrong with the archive itself (``Archive/problems``' first): what isn't shown may be in it.
    var problem: String?
    /// The archive's file was opened, or couldn't be: a server it's on isn't still being waited for.
    var hasAnswered = false

    nonisolated init() {}

    func apply(_ update: Update) {
        guard update.snapshot.version > snapshot.version else { return }
        let interval = MapSignposts.signposter.beginInterval("Apply")
        defer { MapSignposts.signposter.endInterval("Apply", interval) }
        snapshot = update.snapshot
        if let crumbs = update.breadcrumb, breadcrumb != crumbs { breadcrumb = crumbs }
        if let outline = update.outline { self.outline = outline }
        if let shares = update.shares, self.shares != shares { self.shares = shares }
        if totals != update.totals { totals = update.totals }
        if matchCount != update.matchCount { matchCount = update.matchCount }
    }

    struct Crumb: Equatable, Sendable, Identifiable {
        let node: Int32
        let name: String
        var id: Int32 { node }
    }

    struct Share: Equatable, Sendable, Identifiable {
        let fill: UInt8
        let bytes: Int
        var id: UInt8 { fill }
    }

    struct Totals: Equatable, Sendable {
        var entries = 0
        var bytes = 0
        /// The archive's whole decoded size, where the format states it (`.aea`) before the walk ends.
        var expectedBytes: Int?
        var isComplete = false
    }

    struct Update: Sendable {
        var snapshot: MapSnapshot
        /// `nil` (and `shares`): unchanged, for a layout that only followed the map's pan or zoom.
        var breadcrumb: [Crumb]?
        /// `nil`: unchanged (the outline is hidden, or nothing it shows changed).
        var outline: OutlineRows?
        var shares: [Share]?
        var totals: Totals
        var matchCount: Int?
    }
}

/// A selection's size, for the extract command's title.
struct SelectionTotals: Equatable, Sendable {
    /// The items selected (a folder is one, with whatever selected is inside it).
    var items = 0
    /// Bytes under them, each counted once.
    var bytes = 0
}

/// A run of items too small to draw, as its hover tag lists it.
struct RunSummary: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let name: String
        let bytes: Int
        let isFolder: Bool
    }

    /// The largest, largest first.
    var items: [Item] = []
}

/// An archive's tree and the layouts of it, for one inspector window.
///
/// Two locks, never one inside the other: `view` holds what the window sets (size, zoom, coloring, the outline and
/// its expansion) and the layout requests, and is held only to read or write those few values, so the main actor never
/// waits behind a layout; `content` holds the tree and the search, and is taken only on the document's queue (the
/// feed's batches, layouts, search slices) and by the reader's off-main calls (extraction, runs of siblings).
final class InspectorDocument: Sendable {
    /// While reading, how often the feed's batches are taken and the map laid out again: 30 Hz, a quarter of the frame
    /// rate, so drawing a new snapshot never competes with every frame.
    static let publishInterval = Duration.milliseconds(33)
    /// While entries arrive, how often the outline's rows are rebuilt (each rebuild makes `List` read every row's id).
    static let outlineInterval = Duration.milliseconds(250)
    /// Nodes a search matches per turn on the queue: batches and layouts run between slices.
    static let searchSlice = 20000

    private struct View {
        var colorBy = Inspector.ColorBy.type
        var zoom: Int32?
        var size = CGSize.zero
        var wantsOutline = false
        /// The outline was just shown: its rows are built at the next layout even if nothing else changed.
        var outlineInvalidated = false
        var expansion = OutlineExpansion()
        /// Changes with every expansion change: part of what the outline was built from.
        var expansionVersion = 0
        /// Where the map is seen from, and what the last snapshot was made for.
        var transform = MapTransform.identity
        var laidOut: MapTransform?
        /// Something besides the transform changed: the next layout also makes the breadcrumb, legend, and outline.
        var needsDetails = true
        var needsLayout = false
        var isLayingOut = false
    }

    private struct Content {
        var tree = ArchiveTree()
        /// Each node's type family (files only; computed once, when the node arrives).
        var families: [UInt8] = [MapFill.folder]
        var expectedBytes: Int?
        var decodingGroups = DecodingGroups.alone
        /// ``InspectorDocument/decodedByteCounts(_:)``, of the tree as it was at that version.
        var decodedByteCounts: (treeVersion: Int, counts: [Int])?
        var isComplete = false
        /// The read ended, whether or not every entry was read: the outline's last rows are built.
        var isFinished = false
        var version = 0
        /// Changes with whatever moves the world's layout: entries, the search's marks, a new read.
        var treeVersion = 0
        let geometry = MapGeometry()
        var search: TreeSearch?
        /// What the last outline was built from, and when; whether entries have arrived since.
        var outlineKey: OutlineKey?
        var outlineBuilt: ContinuousClock.Instant?
        var outlineIsStale = false
        var outlineGeneration = 0
    }

    private struct OutlineKey: Equatable {
        var root: Int32
        var colorBy: Inspector.ColorBy
        var expansionVersion: Int
        var searchGeneration: Int?
        var searchIsCaughtUp: Bool
        var isFinished: Bool
    }

    private let view = Mutex(View())
    private let content = Mutex(Content())
    /// The latest search asked for: an older one's slices stop.
    private let searchGeneration = Atomic(0)
    /// What the views draw (they hand the document their size and the outline's visibility and expansion).
    let model = InspectorModel()
    /// Where batches are taken, layouts made, and searches run: a queue of the document's own, not the cooperative
    /// pool, which a walk's parallel decoding fills (a pump and layouts there ran every 300 ms instead of every 33
    /// while Xcode's archive was read). Serial: batches are appended in the order taken.
    private let queue = DispatchQueue(label: "com.jonshier.Unwrap.inspector", qos: .userInitiated)

    init() {}

    // MARK: Reading

    /// Starts over (a new read, after a credential), once anything queued before has run. A search stays, matching
    /// the new tree's nodes as they arrive; the outline's expansion goes with the old tree's nodes.
    func reset() async {
        await onQueue { [self] in
            content.withLock { content in
                content.tree = ArchiveTree()
                content.treeVersion += 1
                content.families = [MapFill.folder]
                content.expectedBytes = nil
                content.isComplete = false
                content.isFinished = false
                content.search = content.search?.restarted(nodeCount: content.tree.nodeCount)
                content.outlineKey = nil
            }
            view.withLock { view in
                view.expansion = OutlineExpansion()
                view.expansionVersion += 1
            }
            requestLayout()
        }
    }

    /// Takes `feed`'s batches into the document every ``publishInterval`` until ``finish(_:pump:isComplete:)``.
    func pump(_ feed: CatalogFeed) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(Self.publishInterval / .nanoseconds(1))), leeway: .milliseconds(2))
        timer.setEventHandler { [self] in
            ingest(feed.take(), expectedBytes: feed.expectedSize, isComplete: false, isFinished: false)
        }
        timer.resume()
        return timer
    }

    /// Stops `pump` and takes what the walk published last. On the queue: a tick that took batches has appended them
    /// before these are taken (a cancel elsewhere doesn't wait for a running tick, whose batches would then come after
    /// these: out of order).
    func finish(_ feed: CatalogFeed, pump: DispatchSourceTimer, isComplete: Bool) async {
        await onQueue { [self] in
            pump.cancel()
            ingest(feed.take(), expectedBytes: feed.expectedSize, isComplete: isComplete, isFinished: true)
        }
    }

    private func onQueue<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result, Never>) in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    /// Adds the batches a feed published (matching them against the search, once its scan has caught up), and lays
    /// out again. On the queue only.
    private func ingest(_ batches: [CatalogBatch], expectedBytes: Int?, isComplete: Bool, isFinished: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        let interval = MapSignposts.signposter.beginInterval("Ingest", "\(batches.count) batches")
        defer { MapSignposts.signposter.endInterval("Ingest", interval) }
        let changed = content.withLock { content in
            let before = content.tree.nodeCount
            for batch in batches { content.tree.append(batch) }
            let after = content.tree.nodeCount
            if after > before {
                Self.classify(&content, from: before)
                content.outlineIsStale = true
            }
            if !batches.isEmpty { content.search?.follow(content.tree, grownFrom: before) }
            let changed = after > before || content.expectedBytes != expectedBytes || content.isComplete != isComplete || content.isFinished != isFinished
            content.expectedBytes = expectedBytes
            content.isComplete = isComplete
            content.isFinished = isFinished
            if changed { content.treeVersion += 1 }
            return changed
        }
        if changed { requestLayout() }
    }

    /// Families of the nodes from `start` on: their names' extensions and their modes, once.
    private static func classify(_ content: inout Content, from start: Int) {
        let count = content.tree.nodeCount
        content.families.reserveCapacity(count)
        for node in Int32(start)..<Int32(count) {
            if content.tree.isFolder(node) {
                content.families.append(MapFill.folder)
            } else {
                let name = content.tree.name(of: node)
                content.families.append(UInt8(TypeFamily(name: name.bytes, mode: content.tree.mode(of: node)).rawValue))
            }
        }
    }

    // MARK: What the window asks for (on the main actor: the view lock only)

    func setSize(_ size: CGSize) {
        changeView { view in
            guard view.size != size else { return false }
            view.size = size
            return true
        }
    }

    func setView(zoom: Int32?, colorBy: Inspector.ColorBy) {
        changeView { view in
            guard view.zoom != zoom || view.colorBy != colorBy else { return false }
            view.zoom = zoom
            view.colorBy = colorBy
            return true
        }
    }

    func setWantsOutline(_ wantsOutline: Bool) {
        changeView { view in
            guard view.wantsOutline != wantsOutline else { return false }
            view.wantsOutline = wantsOutline
            view.outlineInvalidated = wantsOutline
            return true
        }
    }

    /// Opens or closes `folder` in the outline, with `root` the map's zoom root (what a collapse is remembered under).
    func setExpanded(_ folder: Int32, _ isExpanded: Bool, root: Int32) {
        changeView { view in
            view.expansion.set(folder, isExpanded: isExpanded, root: root)
            view.expansionVersion += 1
            return true
        }
    }

    /// Where the map is seen from. A snapshot made for another transform is drawn moved and scaled to this one until the
    /// next lands, so a new one is made only when that would show too little (the scale is a quarter off, or the view
    /// passed the snapshot's overscan) or the transform has `settled` (a gesture ended).
    func setTransform(_ transform: MapTransform, settled: Bool) {
        let start = view.withLock { view -> Bool in
            view.transform = transform
            if let laidOut = view.laidOut {
                guard laidOut != transform else { return false }
                let ratio = transform.scale / laidOut.scale
                let size = view.size
                let shown = CGRect(origin: transform.origin, size: CGSize(width: size.width / transform.scale, height: size.height / transform.scale))
                let covered = CGRect(origin: laidOut.origin, size: CGSize(width: size.width / laidOut.scale, height: size.height / laidOut.scale))
                    .insetBy(dx: -MapLayout.overscan * size.width / laidOut.scale, dy: -MapLayout.overscan * size.height / laidOut.scale)
                guard settled || ratio < 0.8 || ratio > 1.25 || !covered.contains(shown) else { return false }
            }
            return Self.markNeedsLayout(&view)
        }
        if start { queue.async { [self] in layOut() } }
    }

    /// Applies `change` and, when it changed something, asks for a layout with its details.
    private func changeView(_ change: (inout View) -> Bool) {
        let start = view.withLock { view in
            guard change(&view) else { return false }
            view.needsDetails = true
            return Self.markNeedsLayout(&view)
        }
        if start { queue.async { [self] in layOut() } }
    }

    // MARK: Search

    /// Searches for `text` (empty: no search), replacing any search before it. Returns once the scan has caught up
    /// with the tree (nodes arriving later are matched as they're ingested): what matched, and where. `nil` when a newer
    /// search replaced this one, or for an empty query.
    func search(_ text: String) async -> SearchSummary? {
        let generation = searchGeneration.add(1, ordering: .relaxed).newValue
        return await withCheckedContinuation { (continuation: CheckedContinuation<SearchSummary?, Never>) in
            queue.async { [self] in
                let isSearching = content.withLock { content in
                    content.search = text.isEmpty ? nil : TreeSearch(query: SearchQuery(text), generation: generation, nodeCount: content.tree.nodeCount)
                    content.treeVersion += 1
                    return !text.isEmpty
                }
                guard isSearching else {
                    requestLayout()
                    return continuation.resume(returning: nil)
                }
                scanSlice(generation, continuation)
            }
        }
    }

    /// Matches the next slice of nodes, then lets the queue's other work run before the next. On the queue only.
    private func scanSlice(_ generation: Int, _ continuation: CheckedContinuation<SearchSummary?, Never>) {
        dispatchPrecondition(condition: .onQueue(queue))
        enum Step { case superseded, scanning, done(SearchSummary) }
        let interval = MapSignposts.signposter.beginInterval("Search")
        let step = content.withLock { content -> Step in
            guard searchGeneration.load(ordering: .relaxed) == generation, content.search?.generation == generation else { return .superseded }
            content.search?.scan(content.tree, limit: Self.searchSlice)
            content.outlineIsStale = true
            content.treeVersion += 1
            guard let search = content.search, search.isCaughtUp(with: content.tree) else { return .scanning }
            return .done(search.summary(in: content.tree))
        }
        MapSignposts.signposter.endInterval("Search", interval)
        switch step {
        case .superseded:
            continuation.resume(returning: nil)
        case .scanning:
            queue.async { [self] in scanSlice(generation, continuation) }
        case let .done(summary):
            requestLayout()
            continuation.resume(returning: summary)
        }
    }

    /// Every match, as the fewest nodes covering them (none under another).
    func coveringMatches() async -> [Int32] {
        await onQueue { [self] in
            content.withLock { content in content.search?.coveringMatches(in: content.tree) ?? [] }
        }
    }

    // MARK: What the reader asks for (off the main actor)

    /// What expanding `nodes` takes: their entries (`nil` for everything), re-rooted at their common parent, so one
    /// item comes out as itself and several in a folder named for the archive (Finder-like).
    func extraction(of nodes: [Int32]) -> ExpansionSelection? {
        content.withLock { Self.extraction(of: nodes, in: $0.tree) }
    }

    private static func extraction(of nodes: [Int32], in tree: ArchiveTree) -> ExpansionSelection? {
        guard !nodes.isEmpty, nodes.allSatisfy({ $0 > 0 && Int($0) < tree.nodeCount }) else { return nil }
        let common = commonFolder(of: nodes, in: tree)
        // (All the entries there are, but in a folder that none of them describes: that's still stripped.)
        guard let entries = tree.selection(for: nodes, namesAll: common != ArchiveTree.root) else { return nil }
        return ExpansionSelection(entries: entries, strippedComponents: components(of: common, in: tree).count, itemCount: nodes.count)
    }

    /// The deepest folder holding every node: its path's components are what's stripped.
    private static func commonFolder(of nodes: [Int32], in tree: ArchiveTree) -> Int32 {
        var common = tree.parent(of: nodes[0]) ?? ArchiveTree.root
        for node in nodes.dropFirst() {
            while common != ArchiveTree.root, !isAncestor(common, of: node, in: tree) {
                common = tree.parent(of: common) ?? ArchiveTree.root
            }
        }
        return common
    }

    /// What dragging `nodes` out takes: their extraction, and each one's path in what it makes. (With everything at the top
    /// chosen, the extraction is the whole archive's, and nothing is stripped either.)
    func staging(of nodes: [Int32]) -> StagedSelection? {
        content.withLock { content in
            let tree = content.tree
            guard !nodes.isEmpty, nodes.allSatisfy({ $0 > 0 && Int($0) < tree.nodeCount }) else { return nil }
            let selection = Self.extraction(of: nodes, in: tree)
            let stripped = selection?.strippedComponents ?? 0
            let paths = nodes.map { ($0, Self.components(of: $0, in: tree).dropFirst(stripped).joined(separator: "/")) }
            return StagedSelection(selection: selection, paths: Dictionary(paths) { first, _ in first })
        }
    }

    /// The most files a preview steps through: they're in the feature's state.
    private static let maximumPreviewItems = 1_000

    /// The files among `nodes` (folders and links have no contents to preview), in archive order, with what decoding each
    /// takes.
    func previewItems(of nodes: [Int32]) -> [PreviewItem] {
        content.withLock { content in
            let tree = content.tree
            let files = nodes.sorted().filter { node in
                guard node > 0, Int(node) < tree.nodeCount, !tree.isFolder(node) else { return false }
                return tree.kind(of: node) == .file || tree.kind(of: node) == .hardLink
            }.prefix(Self.maximumPreviewItems)
            guard !files.isEmpty else { return [] }
            let decoded = Self.decodedByteCounts(&content)
            return files.map { node in
                let entry = tree.entry(of: node)
                let bytes = entry.flatMap { decoded.indices.contains($0) ? decoded[$0] : nil } ?? tree.size(of: node)
                return PreviewItem(node: node, name: tree.name(of: node).description, bytesToDecode: bytes)
            }
        }
    }

    /// What's decoded to have each entry, where that's more than itself: counted once for a tree, as every step of an open
    /// Quick Look panel asks.
    private static func decodedByteCounts(_ content: inout Content) -> [Int] {
        guard content.decodingGroups != .alone else { return [] }
        if let known = content.decodedByteCounts, known.treeVersion == content.treeVersion { return known.counts }
        let tree = content.tree
        // The entries' sizes in archive order. (Entries the tree leaves out count as nothing.)
        var sizes = [Int](repeating: 0, count: tree.entryCount)
        for node in 0..<Int32(tree.nodeCount) {
            if let entry = tree.entry(of: node), sizes.indices.contains(entry) { sizes[entry] = tree.size(of: node) }
        }
        let counts = content.decodingGroups.decodedByteCounts(sizes: sizes)
        content.decodedByteCounts = (content.treeVersion, counts)
        return counts
    }

    /// What decoding one entry takes besides itself, once the archive is open.
    func setDecodingGroups(_ groups: DecodingGroups) {
        content.withLock { content in
            content.decodingGroups = groups
            content.decodedByteCounts = nil
        }
    }

    /// The components of `folder`'s path that extraction writes: a stored name's empty and `.` components (`a//b`,
    /// `a/./b`) name no folder on disk (Disk's `EntryPath` drops them), so stripping counts only the others.
    private static func components(of folder: Int32, in tree: ArchiveTree) -> [String] {
        var components: [String] = []
        var node: Int32? = folder
        while let current = node, current != ArchiveTree.root {
            // A few ancestors, once per extraction: their text is cheap enough.
            let name = tree.name(of: current).description
            if !name.isEmpty, name != "." { components.append(name) }
            node = tree.parent(of: current)
        }
        return components.reversed()
    }

    /// `run`'s nodes: the folder's children between its ends, in archive order.
    func nodes(in run: SiblingRun) -> [Int32] {
        content.withLock { content in
            guard run.folder >= 0, Int(run.folder) < content.tree.nodeCount else { return [] }
            let children = Array(content.tree.children(of: run.folder))
            func position(of node: Int32?, otherwise: Int) -> Int? {
                guard let node else { return otherwise }
                return children.firstIndex(of: node)
            }
            guard !children.isEmpty, let start = position(of: run.first, otherwise: 0),
                  let end = position(of: run.last, otherwise: children.count - 1) else { return [] }
            return Array(children[min(start, end)...max(start, end)])
        }
    }

    /// The names and sizes of an aggregate's largest members (the layout kept their ids), for its hover tag. On the
    /// queue, not the cooperative pool a walk's decoding fills.
    func summary(of aggregate: MapAggregate) async -> RunSummary {
        let nodes = aggregate.largestNodes
        let items = await onQueue { [self] in
            content.withLock { content in
                let tree = content.tree
                return nodes.compactMap { node -> RunSummary.Item? in
                    guard Int(node) < tree.nodeCount else { return nil }
                    return RunSummary.Item(name: tree.name(of: node).description, bytes: tree.totalSize(of: node), isFolder: tree.isFolder(node))
                }
            }
        }
        return RunSummary(items: items)
    }

    /// How many items a selection is and the bytes extracting it writes: an item inside another selected folder is
    /// counted once, with that folder. On the queue.
    func totals(of selection: Set<Int32>) async -> SelectionTotals {
        await onQueue { [self] in
            content.withLock { content in
                let tree = content.tree
                var totals = SelectionTotals()
                for node in selection where node > 0 && Int(node) < tree.nodeCount {
                    var ancestor = tree.parent(of: node)
                    var isNested = false
                    while let current = ancestor, !isNested {
                        isNested = selection.contains(current)
                        ancestor = tree.parent(of: current)
                    }
                    guard !isNested else { continue }
                    totals.items += 1
                    totals.bytes += tree.totalSize(of: node)
                }
                return totals
            }
        }
    }

    func node(at path: String) -> Int32? {
        content.withLock { $0.tree.node(at: ArchivePath(path)) }
    }

    /// The outline's rows with `expanded` open (and the path to `zoom`, or to where the map opens), as the pane would
    /// show them: for tests.
    func outline(expanding expanded: Set<Int32>, zoom: Int32?) async -> [OutlineRow] {
        await onQueue { [self] in
            content.withLock { content in
                let source = TreeSource(tree: content.tree, families: content.families, colorBy: .type, marks: content.search?.marks)
                let root = Self.focus(zoom: zoom, source)
                return OutlineBuilder.rows(source, root: root, expansion: OutlineExpansion(expanded: expanded), search: content.search)
            }
        }
    }

    private static func isAncestor(_ ancestor: Int32, of node: Int32, in tree: ArchiveTree) -> Bool {
        var current = tree.parent(of: node)
        while let next = current {
            if next == ancestor { return true }
            current = tree.parent(of: next)
        }
        return false
    }

    // MARK: Layout

    /// Whether the caller starts the layout worker (none runs): requests made while one runs fold into its next pass.
    private static func markNeedsLayout(_ view: inout View) -> Bool {
        view.needsLayout = true
        guard !view.isLayingOut else { return false }
        view.isLayingOut = true
        return true
    }

    /// Lays out again soon (from the queue), with the details: something besides the transform changed.
    private func requestLayout() {
        let start = view.withLock { view in
            view.needsDetails = true
            return Self.markNeedsLayout(&view)
        }
        if start { queue.async { [self] in layOut() } }
    }

    /// One layout, then another turn of the queue if more was asked for meanwhile: batches and search slices run
    /// between layouts, however fast a gesture asks for them.
    private func layOut() {
        guard let update = nextUpdate() else { return }
        Task { @MainActor [model] in model.apply(update) }
        queue.async { [self] in layOut() }
    }

    /// The focus folder for `zoom`: a zoom into a tree that's since been reset (a read started over) is no node yet, so
    /// the opening view.
    private static func focus(zoom: Int32?, _ source: TreeSource) -> Int32 {
        let tree = source.tree
        let valid = zoom.flatMap { Int($0) < tree.nodeCount && tree.isFolder($0) ? $0 : nil }
        return valid ?? MapLayout.displayRoot(source, from: ArchiveTree.root)
    }

    /// The unread part, while the format's total says there's more: a region of its own at the opening view's end.
    private static func pending(_ content: Content) -> Int {
        content.isComplete ? 0 : max(0, (content.expectedBytes ?? 0) - content.tree.totalSize(of: ArchiveTree.root))
    }

    /// The world's layout for a view of `size`, made current.
    private static func prepareGeometry(_ content: Content, _ source: TreeSource, root: Int32, size: CGSize) {
        let key = MapGeometry.Key(tree: content.treeVersion, size: size, root: root, pending: pending(content))
        content.geometry.prepare(key, coloring: source.colorBy == .type ? 0 : 1)
    }

    /// The next layout, or `nil` (and the worker stops) when nothing asked for one since the last.
    private func nextUpdate() -> InspectorModel.Update? {
        // What the window set, copied out: the view lock is never held across a layout.
        let settings = view.withLock { view -> View? in
            guard view.needsLayout else {
                view.isLayingOut = false
                return nil
            }
            view.needsLayout = false
            let settings = view
            view.outlineInvalidated = false
            view.needsDetails = false
            view.laidOut = view.transform
            return settings
        }
        guard let settings else { return nil }
        return content.withLock { content in
            let interval = MapSignposts.signposter.beginInterval("Layout")
            defer { MapSignposts.signposter.endInterval("Layout", interval) }
            content.version += 1
            let tree = content.tree
            let source = TreeSource(tree: tree, families: content.families, colorBy: settings.colorBy, marks: content.search?.marks)
            // The map always lays out the opening view: zooming only changes where it's seen from.
            let root = MapLayout.displayRoot(source, from: ArchiveTree.root)
            let snapshot: MapSnapshot
            if settings.size.width > 0, settings.size.height > 0 {
                Self.prepareGeometry(content, source, root: root, size: settings.size)
                snapshot = MapLayout.layout(
                    source, root: root, world: settings.size, transform: settings.transform, pending: Self.pending(content), version: content.version,
                    geometry: content.geometry
                )
            } else {
                snapshot = MapSnapshot(viewSize: settings.size, transform: settings.transform, bounds: .zero, root: root, version: content.version, geometryVersion: 0)
            }
            let totals = InspectorModel.Totals(
                entries: tree.entryCount, bytes: tree.totalSize(of: ArchiveTree.root), expectedBytes: content.expectedBytes, isComplete: content.isComplete
            )
            guard settings.needsDetails else {
                return InspectorModel.Update(snapshot: snapshot, totals: totals, matchCount: content.search?.count)
            }
            let focus = Self.focus(zoom: settings.zoom, source)
            var breadcrumb: [InspectorModel.Crumb] = []
            var node: Int32? = focus
            while let current = node, current != ArchiveTree.root {
                breadcrumb.append(InspectorModel.Crumb(node: current, name: tree.name(of: current).description))
                node = tree.parent(of: current)
            }
            breadcrumb.reverse()
            return InspectorModel.Update(
                snapshot: snapshot, breadcrumb: breadcrumb, outline: outline(&content, source, root: focus, settings),
                shares: Self.shares(under: focus, source), totals: totals, matchCount: content.search?.count
            )
        }
    }

    /// `node`'s place in the world (`nil`: the opening view's whole), for a zoom to fit: an item without bytes, which
    /// has none, takes its folder's; a folder at or above the opening view is all of it.
    func worldRect(of node: Int32?) async -> CGRect? {
        let (size, colorBy) = view.withLock { ($0.size, $0.colorBy) }
        guard size.width > 0, size.height > 0 else { return nil }
        let whole = CGRect(origin: .zero, size: size)
        guard let node else { return whole }
        return await onQueue { [self] in
            content.withLock { content in
                let tree = content.tree
                guard node >= 0, Int(node) < tree.nodeCount else { return nil }
                let source = TreeSource(tree: tree, families: content.families, colorBy: colorBy, marks: content.search?.marks)
                let root = MapLayout.displayRoot(source, from: ArchiveTree.root)
                if node == root || Self.isAncestor(node, of: root, in: tree) { return whole }
                var target = node
                while tree.totalSize(of: target) == 0, let parent = tree.parent(of: target), parent != root {
                    target = parent
                }
                Self.prepareGeometry(content, source, root: root, size: size)
                return MapLayout.worldRect(
                    of: target, source, root: root, world: size, pending: Self.pending(content), geometry: content.geometry, parent: tree.parent(of:)
                ) ?? whole
            }
        }
    }

    /// The outline's rows, when it's shown and what it shows changed: at once for a change of what's open, the zoom,
    /// the coloring, the search, or the read's end; for entries arriving, at most every ``outlineInterval``.
    private func outline(_ content: inout Content, _ source: TreeSource, root: Int32, _ settings: View) -> OutlineRows? {
        guard settings.wantsOutline else { return nil }
        let key = OutlineKey(
            root: root, colorBy: settings.colorBy, expansionVersion: settings.expansionVersion,
            searchGeneration: content.search?.generation, searchIsCaughtUp: content.search?.isCaughtUp(with: content.tree) ?? true,
            isFinished: content.isFinished
        )
        let now = ContinuousClock.now
        let isDue = content.outlineIsStale && content.outlineBuilt.map { $0.duration(to: now) >= Self.outlineInterval } ?? true
        guard settings.outlineInvalidated || key != content.outlineKey || isDue else { return nil }
        let interval = MapSignposts.signposter.beginInterval("Outline")
        defer { MapSignposts.signposter.endInterval("Outline", interval) }
        content.outlineKey = key
        content.outlineBuilt = now
        content.outlineIsStale = false
        content.outlineGeneration += 1
        let rows = OutlineBuilder.rows(source, root: root, expansion: settings.expansion, search: content.search)
        return OutlineRows(rows: rows, generation: content.outlineGeneration)
    }

    /// Bytes of each fill under `root`, largest first (files only: folders are what they hold).
    private static func shares(under root: Int32, _ source: TreeSource) -> [InspectorModel.Share] {
        var bytes = [Int](repeating: 0, count: MapFill.count)
        source.forEachFile(under: root) { node in
            bytes[Int(source.fill(of: node))] += source.tree.totalSize(of: node)
        }
        return bytes.enumerated()
            .filter { $0.element > 0 }
            .map { InspectorModel.Share(fill: UInt8($0.offset), bytes: $0.element) }
            .sorted { $0.bytes > $1.bytes }
    }
}
