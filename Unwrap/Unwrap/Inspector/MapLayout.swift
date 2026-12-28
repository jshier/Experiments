import CoreGraphics
import SwiftUI

// The inspector's map: an ordered strip treemap from a folder down, built off the main actor into an immutable
// `MapSnapshot` (a struct of arrays of rectangles, one batched path per fill, a hit-testing grid, and the few labels
// that fit). Runs of items too small to see are merged into aggregates, so a layout holds at most a few thousand shapes
// however many entries the archive has. Nothing here reads the main actor; nothing on the main actor reads the tree.

/// What the layout needs from the archive's tree, so the engine can be tested without an archive.
protocol MapSource {
    func isFolder(_ node: Int32) -> Bool
    /// Bytes at or under the node (the area it gets).
    func totalSize(_ node: Int32) -> Int
    /// Entries at or under the node (an aggregate's count).
    func totalCount(_ node: Int32) -> Int
    /// Children in archive order.
    func forEachChild(of node: Int32, _ body: (Int32) -> Void)
    /// The siblings from `first` through `last`, in archive order (a run of a folder's children): without walking
    /// from the folder's first child. Stops at the folder's last child if `last` isn't after `first`.
    func forEachSibling(from first: Int32, through last: Int32, _ body: (Int32) -> Void)
    /// An item's fill (``MapFill``): its type family or compression bucket; for a folder, what its contents are mostly.
    func fill(of node: Int32) -> UInt8
    func name(of node: Int32) -> String
    /// Whether a search is in effect (its marks are drawn, even when nothing matched).
    var isSearching: Bool { get }
    /// A node's ``SearchMarks`` bits.
    func searchMarks(of node: Int32) -> UInt8
}

/// What a search found at a node: bits of a byte per node.
enum SearchMarks {
    /// The node's name matches.
    static let matches: UInt8 = 1
    /// Something under the node matches.
    static let holds: UInt8 = 2
    /// The node's name matches, but the node isn't shown (nor counted).
    static let hidden: UInt8 = 4
}

/// One fill's cells as the map draws them: corners slightly rounded, an opaque border around a translucent interior.
/// A cell too small for an interior is drawn solid.
struct MapCells: Sendable {
    /// The borders, filled even-odd: each cell's outline with its interior's outline inside it (a folder's cells nest
    /// with room between, so the rule holds through every level).
    private(set) var borders = Path()
    /// The interiors, drawn translucent.
    private(set) var interiors = Path()
    /// Every cell's whole shape: what a veil or the unread region's hatching covers.
    private(set) var shapes = Path()

    static let borderWidth: CGFloat = 1
    /// How much of the hue an interior keeps: over a dark background less translucency, or the interiors go muddy
    /// (measured on the preview renders).
    static func interiorOpacity(dark: Bool) -> Double {
        dark ? 0.82 : 0.7
    }

    /// Cells narrower than this are drawn solid: an interior would be a pixel or less.
    private static let minimumBorderedSide: CGFloat = 5

    var isEmpty: Bool {
        shapes.isEmpty
    }

    mutating func add(_ rect: CGRect) {
        let side = min(rect.width, rect.height)
        let radius = Self.radius(side)
        Self.addShape(rect, radius: radius, to: &shapes)
        guard side >= Self.minimumBorderedSide else {
            Self.addShape(rect, radius: radius, to: &borders)
            return
        }
        let inner = rect.insetBy(dx: Self.borderWidth, dy: Self.borderWidth)
        Self.addShape(rect, radius: radius, to: &borders)
        Self.addShape(inner, radius: radius - Self.borderWidth, to: &borders)
        Self.addShape(inner, radius: radius - Self.borderWidth, to: &interiors)
    }

    /// A rectangle in the cells' shape: the outlines and veils the overlay draws use it too.
    static func addShape(_ rect: CGRect, to path: inout Path) {
        addShape(rect, radius: radius(min(rect.width, rect.height)), to: &path)
    }

    /// Slightly rounded: 3 points, less on small cells so they stay rectangles.
    private static func radius(_ side: CGFloat) -> CGFloat {
        min(3, side / 4)
    }

    private static func addShape(_ rect: CGRect, radius: CGFloat, to path: inout Path) {
        // Circular corners: cheaper to fill than continuous ones, and alike at these radii.
        if radius >= 0.5 {
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), style: .circular)
        } else {
            path.addRect(rect)
        }
    }
}

/// Fill indices into the map's palette: 0–7 `TypeFamily`, then the non-categorical fills, then the compression
/// buckets (diverging, `MapFill.compression(ratio:)`).
enum MapFill {
    static let aggregate: UInt8 = 8
    static let folder: UInt8 = 9
    /// Bytes not read yet while a stream format's entries arrive (hatched).
    static let pending: UInt8 = 10
    static let firstCompression: UInt8 = 11
    static let compressionBuckets = 7
    static let count = Int(firstCompression) + compressionBuckets

    /// The bucket of a stored-to-original ratio: the first (most compressed) under 0.15, the last (stored or grown) at
    /// 1 and above.
    static func compression(ratio: Double) -> UInt8 {
        let bounds = [0.15, 0.3, 0.45, 0.6, 0.75, 0.95]
        let bucket = bounds.firstIndex { ratio < $0 } ?? bounds.count
        return firstCompression + UInt8(bucket)
    }
}

/// A run of neighbouring items too small to draw, merged into one rectangle.
struct MapAggregate: Sendable {
    /// How many of a run's largest members it keeps (its hover tag's list).
    static let largestCount = 8

    var parent: Int32
    /// Entries under the run (its members and what they hold).
    var count: Int
    /// The folder's children in the run.
    var members: Int
    var bytes: Int
    /// The run's first and last nodes, in archive order.
    var first: Int32
    var last: Int32
    /// The run's largest members, largest first (`-1` past the last): kept as it's merged, so the hover tag needs only
    /// their names. Inline: no allocation per aggregate.
    var largest = InlineArray<8, Int32>(repeating: -1)
    var largestBytes = InlineArray<8, Int>(repeating: -1)
    /// A member is, or holds, a search match.
    var holdsMatch = false

    init(parent: Int32, first: Int32) {
        self.parent = parent
        count = 0
        members = 0
        bytes = 0
        self.first = first
        last = first
    }

    /// Adds `node` (`bytes`, `count` entries under it) at the run's end.
    mutating func append(_ node: Int32, bytes: Int, count: Int, marks: UInt8) {
        self.count += count
        members += 1
        self.bytes += bytes
        last = node
        if marks != 0 { holdsMatch = true }
        guard bytes > largestBytes[Self.largestCount - 1] else { return }
        // Insertion into the few kept, largest first.
        var place = Self.largestCount - 1
        while place > 0, bytes > largestBytes[place - 1] {
            largest[place] = largest[place - 1]
            largestBytes[place] = largestBytes[place - 1]
            place -= 1
        }
        largest[place] = node
        largestBytes[place] = bytes
    }

    /// The largest members kept, largest first.
    var largestNodes: [Int32] {
        (0..<Self.largestCount).map { largest[$0] }.filter { $0 >= 0 }
    }
}

struct MapLabel: Sendable, Equatable {
    enum Style: UInt8, Sendable { case folderHeader, folderChip, item, aggregate }

    var frame: CGRect
    var text: String
    var style: Style
}

/// One layout of the map: immutable, made off the main actor, drawn and hit-tested on it.
struct MapSnapshot: Sendable {
    /// Rectangles in drawing order (a folder before what's inside it).
    private(set) var x: [Float32] = []
    private(set) var y: [Float32] = []
    private(set) var width: [Float32] = []
    private(set) var height: [Float32] = []
    private(set) var fills: [UInt8] = []
    /// The tree node each rectangle stands for; negative: aggregate `-1 - node`; `Int32.min`: the pending region.
    private(set) var nodes: [Int32] = []
    /// The folder node each rectangle is drawn inside (``root`` for the top level): arrow keys move between siblings,
    /// up to the parent, and down to the first child without the tree.
    private(set) var parents: [Int32] = []
    /// Each rectangle's item name (empty for aggregates and the pending region) and bytes, for the hover tag and
    /// accessibility: the main actor reads these, never the tree.
    private(set) var names: [String] = []
    private(set) var bytes: [Int] = []
    /// Whether each rectangle is a folder (drawn with its insides, or as one fill when small).
    private(set) var folders: [Bool] = []
    private(set) var aggregates: [MapAggregate] = []
    /// Bytes laid out at the root: what shares are of.
    fileprivate(set) var rootBytes = 0
    private(set) var labels: [MapLabel] = []
    /// One set of cell paths per fill (``MapFill``): the base layer is a few fills per palette entry, not one per
    /// rectangle.
    private(set) var cells = [MapCells](repeating: MapCells(), count: MapFill.count)
    /// Entries merged into aggregates (the status line's "N smaller items").
    private(set) var aggregatedEntries = 0
    /// While searching: what's drawn and matches (or holds a match), outlined, and what's drawn and doesn't, veiled.
    /// Folders drawn with their insides are neither unless their own name matches.
    private(set) var isSearching = false
    private(set) var searchHits = Path()
    private(set) var searchMisses = Path()
    private var searchMarks: [SearchMark] = []
    /// The view's size when it was made (the world's: the map at zoom 1 fills it).
    let viewSize: CGSize
    /// What it was made for: its rectangles are view points through this transform.
    let transform: MapTransform
    /// What it covers, in its view points: the view and the overscan around it.
    let bounds: CGRect
    /// The folder laid out (the view the map opens at).
    let root: Int32
    /// World square points per byte at the root (a re-scale, when the expected total changes, is a change here).
    fileprivate(set) var scale = 0.0
    /// Changes with every layout: the base layer redraws only when it does.
    let version: Int
    /// Changes when the world's layout does (entries arrived, a resize, the search's marks): places may have moved.
    let geometryVersion: Int
    private var grid = HitGrid()

    static let empty = MapSnapshot(viewSize: .zero, transform: .identity, bounds: .zero, root: 0, version: 0, geometryVersion: 0)

    init(viewSize: CGSize, transform: MapTransform, bounds: CGRect, root: Int32, version: Int, geometryVersion: Int, isSearching: Bool = false) {
        self.viewSize = viewSize
        self.transform = transform
        self.bounds = bounds
        self.root = root
        self.version = version
        self.geometryVersion = geometryVersion
        self.isSearching = isSearching
    }

    var count: Int { x.count }

    func rect(_ index: Int) -> CGRect {
        CGRect(x: CGFloat(x[index]), y: CGFloat(y[index]), width: CGFloat(width[index]), height: CGFloat(height[index]))
    }

    /// The topmost rectangle under `point` (a later rectangle draws above an earlier one).
    func hit(_ point: CGPoint) -> Int? {
        guard let cell = grid.cell(of: point) else { return nil }
        for member in grid.members(of: cell).reversed() where rect(Int(member)).contains(point) { return Int(member) }
        return nil
    }

    /// The rectangles meeting `area` (a marquee), topmost last.
    func hits(in area: CGRect) -> [Int] {
        var found: [Int] = []
        for cell in grid.cells(meeting: area) {
            for member in grid.members(of: cell) where rect(Int(member)).intersects(area) { found.append(Int(member)) }
        }
        found.sort()
        return found.uniqued()
    }

    /// The rectangle drawn for `node`, when it has one.
    func index(of node: Int32) -> Int? {
        nodes.lastIndex(of: node)
    }

    /// The item drawn after (`step` 1) or before (−1) `index` in the same folder: archive order, since a folder's
    /// children are laid out in it. Aggregates and the unread region aren't items.
    func sibling(of index: Int, step: Int) -> Int? {
        let parent = parents[index]
        var next = index + step
        while next >= 0, next < count {
            if parents[next] == parent, nodes[next] >= 0 { return next }
            next += step
        }
        return nil
    }

    /// The first item drawn inside the folder at `index` (`nil` for a file, or a folder too small to show its insides).
    func firstChild(of index: Int) -> Int? {
        let node = nodes[index]
        guard node >= 0, folders[index] else { return nil }
        // What a folder holds is drawn right after it, so the first rectangle naming it as parent is its first child.
        var next = index + 1
        while next < count {
            if parents[next] == node, nodes[next] >= 0 { return next }
            next += 1
        }
        return nil
    }

    enum SearchMark: UInt8, Sendable { case none, hit, miss }

    fileprivate mutating func add(_ rect: CGRect, fill: UInt8, node: Int32, parent: Int32, name: String = "", bytes: Int = 0, isFolder: Bool = false, search: SearchMark = .none) {
        if isSearching { searchMarks.append(search) }
        folders.append(isFolder)
        parents.append(parent)
        x.append(Float32(rect.minX))
        y.append(Float32(rect.minY))
        width.append(Float32(rect.width))
        height.append(Float32(rect.height))
        fills.append(fill)
        nodes.append(node)
        names.append(name)
        self.bytes.append(bytes)
    }

    fileprivate mutating func finish() {
        var cells = [MapCells](repeating: MapCells(), count: MapFill.count)
        for index in 0..<count {
            // Folders draw as a band behind their contents, which draw over their interiors.
            cells[Int(fills[index])].add(rect(index))
        }
        self.cells = cells
        if isSearching {
            var hits = Path()
            var misses = Path()
            for index in 0..<count {
                switch searchMarks[index] {
                case .hit: MapCells.addShape(rect(index).insetBy(dx: 1, dy: 1), to: &hits)
                case .miss: MapCells.addShape(rect(index), to: &misses)
                case .none: break
                }
            }
            searchHits = hits
            searchMisses = misses
        }
        grid = HitGrid(bounds: bounds, snapshot: self)
    }

    fileprivate mutating func addAggregate(_ aggregate: MapAggregate) -> Int32 {
        aggregates.append(aggregate)
        aggregatedEntries += aggregate.count
        return Int32(aggregates.count - 1)
    }

    fileprivate mutating func addLabel(_ label: MapLabel) {
        labels.append(label)
    }
}

/// A uniform grid of the snapshot's rectangles, for hit tests in time proportional to a cell's members.
private struct HitGrid: Sendable {
    private var origin = CGPoint.zero
    private var cellSize = CGSize(width: 1, height: 1)
    private var columns = 0
    private var rows = 0
    /// Members of every cell, cell after cell (`starts[c]..<starts[c + 1]`): a counting sort, no array per cell.
    private var starts: [Int32] = []
    private var members: [Int32] = []

    init() {}

    init(bounds: CGRect, snapshot: MapSnapshot) {
        guard bounds.width > 0, bounds.height > 0, snapshot.count > 0 else { return }
        origin = bounds.origin
        columns = 48
        rows = 32
        cellSize = CGSize(width: bounds.width / CGFloat(columns), height: bounds.height / CGFloat(rows))
        // Built in locals: a closure mutating the grid's own arrays while one of its methods runs copies the grid on
        // every call (exclusivity), which made a 50 K-rectangle grid take 180 ms.
        let geometry = (origin, cellSize, columns, rows)
        var counts = [Int32](repeating: 0, count: columns * rows + 1)
        for index in 0..<snapshot.count {
            Self.forEachCell(meeting: snapshot.rect(index), geometry) { counts[$0 + 1] += 1 }
        }
        for cell in 0..<(columns * rows) { counts[cell + 1] += counts[cell] }
        var next = counts
        var members = [Int32](repeating: 0, count: Int(counts[columns * rows]))
        for index in 0..<snapshot.count {
            Self.forEachCell(meeting: snapshot.rect(index), geometry) { cell in
                members[Int(next[cell])] = Int32(index)
                next[cell] += 1
            }
        }
        starts = counts
        self.members = members
    }

    func cell(of point: CGPoint) -> Int? {
        guard columns > 0 else { return nil }
        let column = Int(((point.x - origin.x) / cellSize.width).rounded(.down))
        let row = Int(((point.y - origin.y) / cellSize.height).rounded(.down))
        guard (0..<columns).contains(column), (0..<rows).contains(row) else { return nil }
        return row * columns + column
    }

    func members(of cell: Int) -> ArraySlice<Int32> {
        members[Int(starts[cell])..<Int(starts[cell + 1])]
    }

    func cells(meeting area: CGRect) -> [Int] {
        var cells: [Int] = []
        Self.forEachCell(meeting: area, (origin, cellSize, columns, rows)) { cells.append($0) }
        return cells
    }

    private static func forEachCell(meeting rect: CGRect, _ geometry: (CGPoint, CGSize, Int, Int), _ body: (Int) -> Void) {
        let (origin, cellSize, columns, rows) = geometry
        guard columns > 0 else { return }
        let first = max(0, Int(((rect.minX - origin.x) / cellSize.width).rounded(.down)))
        let last = min(columns - 1, Int(((rect.maxX - origin.x) / cellSize.width).rounded(.down)))
        let top = max(0, Int(((rect.minY - origin.y) / cellSize.height).rounded(.down)))
        let bottom = min(rows - 1, Int(((rect.maxY - origin.y) / cellSize.height).rounded(.down)))
        guard first <= last, top <= bottom else { return }
        for row in top...bottom {
            for column in first...last { body(row * columns + column) }
        }
    }
}

private extension [Int] {
    /// A sorted array without repeats.
    func uniqued() -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(count)
        for value in self where result.last != value { result.append(value) }
        return result
    }
}

// MARK: - Layout

enum MapLayout {
    /// An item whose square would have sides under this many points merges into its run's aggregate: big enough to
    /// see and point at. (The hover tag names an aggregate's largest items.)
    static let minimumSide = 12.0
    /// A folder narrower or shorter than this draws as one fill: its insides would be smaller than items may be.
    static let minimumFolderSide = 24.0

    /// Where the map starts when it opens on `node`: past a chain of folders that each hold one folder and nothing else
    /// (`Xcode.app › Contents`), which would only spend headers. The breadcrumb still shows the chain.
    static func displayRoot(_ source: some MapSource, from node: Int32) -> Int32 {
        var current = node
        while source.isFolder(current) {
            var only: Int32?
            var children = 0
            source.forEachChild(of: current) { child in
                children += 1
                only = child
            }
            guard children == 1, let only, source.isFolder(only) else { break }
            current = only
        }
        return current
    }

    /// A folder's or a run's insides show once its shorter side is this many points on screen: the folder's two gaps
    /// and `minimumFolderSide` inside them.
    static let opensAt = minimumFolderSide + 2
    /// How far past the view a snapshot reaches on each side, as a share of the view: panning, and zooming out, between
    /// snapshots show what's there.
    static let overscan = 0.25

    /// The map of `root` filling `world` (the view's size), seen through `transform`: only what's in view (and the
    /// overscan) is placed, each container's items coming from `geometry`'s cache. `pending` bytes (a stream format's
    /// unread part, from its expected size) take a hatched region at the end, so items keep their scale as the rest
    /// arrives.
    static func layout(
        _ source: some MapSource, root: Int32, world: CGSize, transform: MapTransform = .identity, pending: Int = 0, version: Int,
        geometry: MapGeometry
    ) -> MapSnapshot {
        let visibleSize = CGSize(width: world.width / transform.scale, height: world.height / transform.scale)
        let visible = CGRect(origin: transform.origin, size: visibleSize)
            .insetBy(dx: -overscan * visibleSize.width, dy: -overscan * visibleSize.height)
        var walk = Walk(source: source, geometry: geometry, transform: transform, visible: visible, snapshot: MapSnapshot(
            viewSize: world, transform: transform, bounds: transform.toView(visible), root: root, version: version,
            geometryVersion: geometry.version, isSearching: source.isSearching
        ))
        let level = folderLevel(source, folder: root, inner: CGRect(origin: .zero, size: world), scale: 1, pending: pending, geometry: geometry)
        walk.snapshot.scale = level.density
        walk.snapshot.rootBytes = Int(level.bytes)
        for (item, rect) in zip(level.items, level.rects) {
            walk.place(item, world: rect, parent: root, depth: 1, containerScale: 1, density: level.density, clip: nil)
        }
        walk.snapshot.finish()
        return walk.snapshot
    }

    /// `node`'s rectangle in the world (`nil` when it has none: no bytes, or not under `root`), found down its path as
    /// the layout places it: what a zoom to a folder fits.
    static func worldRect(of node: Int32, _ source: some MapSource, root: Int32, world: CGSize, pending: Int, geometry: MapGeometry, parent: (Int32) -> Int32?) -> CGRect? {
        var path: [Int32] = []
        var current: Int32? = node
        while let next = current, next != root {
            path.append(next)
            current = parent(next)
        }
        guard current == root else { return nil }
        let worldRect = CGRect(origin: .zero, size: world)
        guard !path.isEmpty else { return worldRect }
        var level = folderLevel(source, folder: root, inner: worldRect, scale: 1, pending: pending, geometry: geometry)
        var containerScale = 1.0
        var depth = 1
        while let target = path.popLast() {
            // The target's place: its own item, or an aggregate whose run holds it (opened, maybe more than once).
            var found: CGRect?
            var searching = true
            while searching {
                searching = false
                for (item, rect) in zip(level.items, level.rects) {
                    switch item.kind {
                    case let .node(child) where child == target:
                        found = rect
                    case let .aggregate(aggregate) where runHolds(aggregate, target, source):
                        containerScale = aggregateScale(aggregate, rect, containerScale: containerScale, density: level.density)
                        level = runLevel(source, aggregate, in: rect, scale: containerScale, geometry: geometry)
                        searching = true
                    default:
                        continue
                    }
                    break
                }
            }
            guard let rect = found else { return nil }
            if path.isEmpty { return rect }
            let opened = openFolder(target, rect: rect, depth: depth, containerScale: containerScale)
            containerScale = opened.scale
            level = folderLevel(source, folder: target, inner: opened.inner, scale: opened.scale, pending: 0, geometry: geometry)
            depth += 1
        }
        return nil
    }

    private static func runHolds(_ aggregate: MapAggregate, _ node: Int32, _ source: some MapSource) -> Bool {
        var holds = false
        source.forEachSibling(from: aggregate.first, through: aggregate.last) { if $0 == node { holds = true } }
        return holds
    }

    /// Items laid out in a container after merging: a node, an aggregate, or the pending region.
    struct Item {
        enum Kind { case node(Int32), aggregate(MapAggregate), pending }

        var kind: Kind
        var bytes: Double
    }

    /// A container's items and their world rectangles; `density` is world area per byte.
    struct Level {
        var items: [Item] = []
        var rects: [CGRect] = []
        var density = 0.0
        var bytes = 0.0
    }

    /// The scale a folder's insides show from, and where they go: the top levels' large folders (open at zoom 1, at most
    /// three down) keep a header band and insets in world units, as at zoom 1; any other folder's insides fill its
    /// rectangle, and its inset is drawn in screen points.
    static func openFolder(_ node: Int32, rect: CGRect, depth: Int, containerScale: Double) -> (scale: Double, inner: CGRect, isBanded: Bool) {
        let scale = max(containerScale, opensAt / max(min(rect.width, rect.height), .leastNonzeroMagnitude))
        if containerScale == 1, depth <= 3, rect.width > 92, rect.height > 72 {
            return (1, CGRect(x: rect.minX + 3, y: rect.minY + 17, width: rect.width - 6, height: rect.height - 20), true)
        }
        return (scale, rect, false)
    }

    /// The scale an aggregate's members show from: where it's big enough to open, and its largest member stands alone
    /// (so a run never opens into one aggregate of itself).
    static func aggregateScale(_ aggregate: MapAggregate, _ rect: CGRect, containerScale: Double, density: Double) -> Double {
        let largest = max(1, Double(aggregate.largestBytes[0])) * density
        return max(containerScale, opensAt / max(min(rect.width, rect.height), .leastNonzeroMagnitude), minimumSide / largest.squareRoot() * 1.001)
    }

    /// A folder's children (and the unread region, at the root) in `inner`, merged at `scale`: cached per geometry.
    static func folderLevel(_ source: some MapSource, folder: Int32, inner: CGRect, scale: Double, pending: Int, geometry: MapGeometry) -> Level {
        if let level = geometry.levels[.folder(folder)] { return level }
        var level = Level()
        let total = Double(source.totalSize(folder)) + Double(max(0, pending))
        if total > 0, inner.width > 0, inner.height > 0 {
            level.density = Double(inner.width * inner.height) / total
            level.bytes = total
            merge(source, parent: folder, run: nil, minimumBytes: minimumSide * minimumSide / (level.density * scale * scale), into: &level.items)
            if pending > 0 { level.items.append(Item(kind: .pending, bytes: Double(pending))) }
            geometry.lay(&level, in: inner)
        }
        geometry.levels[.folder(folder)] = level
        return level
    }

    /// An aggregate's members in its rectangle, merged at `scale`: cached per geometry.
    static func runLevel(_ source: some MapSource, _ aggregate: MapAggregate, in rect: CGRect, scale: Double, geometry: MapGeometry) -> Level {
        let key = MapGeometry.Container.run(parent: aggregate.parent, first: aggregate.first, last: aggregate.last)
        if let level = geometry.levels[key] { return level }
        var level = Level()
        if aggregate.bytes > 0, rect.width > 0, rect.height > 0 {
            level.density = Double(rect.width * rect.height) / Double(aggregate.bytes)
            level.bytes = Double(aggregate.bytes)
            // Its largest member always stands alone (whatever rounding the density took), so each run inside is
            // smaller than this one and opening runs ends.
            let minimumBytes = min(minimumSide * minimumSide / (level.density * scale * scale), Double(aggregate.largestBytes[0]))
            merge(source, parent: aggregate.parent, run: (aggregate.first, aggregate.last), minimumBytes: minimumBytes, into: &level.items)
            geometry.lay(&level, in: rect)
        }
        geometry.levels[key] = level
        return level
    }

    /// One snapshot's walk: places what's in view, opening folders and aggregates the scale has room for.
    private struct Walk<Source: MapSource> {
        let source: Source
        let geometry: MapGeometry
        let transform: MapTransform
        /// The world in view, with the overscan.
        let visible: CGRect
        var snapshot: MapSnapshot
        /// Folder chips placed so far: a chip or an item's label that would overlap one isn't drawn.
        var chips: [CGRect] = []

        mutating func place(_ item: Item, world rect: CGRect, parent: Int32, depth: Int, containerScale: Double, density: Double, clip: CGRect?) {
            guard rect.intersects(visible) else { return }
            let screen = transform.toView(rect)
            let gap: CGFloat = min(screen.width, screen.height) > 28 ? 1 : 0.5
            var frame = screen.insetBy(dx: gap, dy: gap)
            if let clip { frame = frame.intersection(clip) }
            guard !frame.isNull, frame.width >= 1, frame.height >= 1 else { return }
            switch item.kind {
            case let .node(node):
                placeNode(node, world: rect, frame: frame, parent: parent, depth: depth, containerScale: containerScale, clip: clip)
            case let .aggregate(aggregate):
                let scale = MapLayout.aggregateScale(aggregate, rect, containerScale: containerScale, density: density)
                if transform.scale >= scale {
                    // Open: its members in its place, nothing of its own drawn or hit.
                    let level = MapLayout.runLevel(source, aggregate, in: rect, scale: scale, geometry: geometry)
                    for (member, memberRect) in zip(level.items, level.rects) {
                        place(member, world: memberRect, parent: parent, depth: depth, containerScale: scale, density: level.density, clip: clip)
                    }
                    return
                }
                let index = snapshot.addAggregate(aggregate)
                let mark: MapSnapshot.SearchMark = source.isSearching ? (aggregate.holdsMatch ? .hit : .miss) : .none
                snapshot.add(frame, fill: MapFill.aggregate, node: -1 - index, parent: parent, bytes: aggregate.bytes, search: mark)
                let shown = shownPart(of: frame)
                if shown.width > 64, shown.height > 30 {
                    let text = String(localized: .mapSmallerItems(count: aggregate.count))
                    addLabel(MapLabel(frame: shown.insetBy(dx: 4, dy: 3), text: text, style: .aggregate))
                }
            case .pending:
                snapshot.add(frame, fill: MapFill.pending, node: Int32.min, parent: parent, bytes: Int(item.bytes))
            }
        }

        private mutating func placeNode(_ node: Int32, world rect: CGRect, frame: CGRect, parent: Int32, depth: Int, containerScale: Double, clip: CGRect?) {
            let marks = source.isSearching ? source.searchMarks(of: node) : 0
            // A file or a folder drawn as one fill: outlined when it is or holds a match, veiled otherwise.
            let solidMark: MapSnapshot.SearchMark = source.isSearching ? (marks != 0 ? .hit : .miss) : .none
            let name = source.name(of: node)
            guard source.isFolder(node) else {
                snapshot.add(frame, fill: source.fill(of: node), node: node, parent: parent, name: name, bytes: source.totalSize(node), search: solidMark)
                let shown = shownPart(of: frame)
                if shown.width > 70, shown.height > 30 { addLabel(MapLabel(frame: shown.insetBy(dx: 4, dy: 3), text: name, style: .item)) }
                return
            }
            let opened = MapLayout.openFolder(node, rect: rect, depth: depth, containerScale: containerScale)
            guard transform.scale >= opened.scale else {
                // Too small to show its insides: one fill in what it mostly holds.
                snapshot.add(frame, fill: geometry.fill(of: node, source), node: node, parent: parent, name: name, bytes: source.totalSize(node), isFolder: true, search: solidMark)
                return
            }
            // Drawn with its insides, which carry their own marks: outlined only when its own name matches.
            let bandMark: MapSnapshot.SearchMark = marks & SearchMarks.matches != 0 ? .hit : .none
            snapshot.add(frame, fill: MapFill.folder, node: node, parent: parent, name: name, bytes: source.totalSize(node), isFolder: true, search: bandMark)
            let childClip: CGRect?
            if opened.isBanded {
                // Its name stays in view along the band.
                let left = max(frame.minX, 0) + 4, right = min(frame.maxX, snapshot.viewSize.width) - 4
                let header = CGRect(x: left, y: frame.minY, width: max(0, right - left), height: min(16 * transform.scale, frame.height))
                snapshot.addLabel(MapLabel(frame: header, text: name, style: .folderHeader))
                childClip = clip
            } else {
                childClip = frame.insetBy(dx: 2, dy: 2)
                let shown = shownPart(of: frame)
                if shown.width >= 160, shown.height >= 100 {
                    // A chip at the corner of what's in view, unless an outer folder's is there.
                    let chip = CGRect(x: shown.minX + 4, y: shown.minY + 3, width: min(shown.width - 8, 240), height: 16)
                    if !chips.contains(where: { $0.intersects(chip) }) {
                        chips.append(chip)
                        snapshot.addLabel(MapLabel(frame: chip, text: name, style: .folderChip))
                    }
                }
            }
            let level = MapLayout.folderLevel(source, folder: node, inner: opened.inner, scale: opened.scale, pending: 0, geometry: geometry)
            for (item, itemRect) in zip(level.items, level.rects) {
                place(item, world: itemRect, parent: node, depth: depth + 1, containerScale: opened.scale, density: level.density, clip: childClip)
            }
        }

        /// The part of `frame` in the view (not the overscan): labels stay in it, so a name is seen however far in the
        /// map is zoomed.
        private func shownPart(of frame: CGRect) -> CGRect {
            let shown = frame.intersection(CGRect(origin: .zero, size: snapshot.viewSize))
            return shown.isNull ? .zero : shown
        }

        /// An item's or aggregate's label, unless a folder's chip covers its place.
        private mutating func addLabel(_ label: MapLabel) {
            let line = CGRect(origin: label.frame.origin, size: CGSize(width: label.frame.width, height: 16))
            guard !chips.contains(where: { $0.intersects(line) }) else { return }
            snapshot.addLabel(label)
        }
    }

    /// A folder's children (or the run `first` through `last` of them) in archive order, consecutive ones under
    /// `minimumBytes` merged into aggregates (a run takes its first member's place). Zero-byte items get no area: the
    /// outline and the folder's counts carry them.
    private static func merge(_ source: some MapSource, parent folder: Int32, run members: (first: Int32, last: Int32)?, minimumBytes: Double, into items: inout [Item]) {
        items.removeAll(keepingCapacity: true)
        var run: MapAggregate?
        func flush() {
            guard let current = run else { return }
            if current.first == current.last {
                items.append(Item(kind: .node(current.first), bytes: Double(current.bytes)))
            } else {
                items.append(Item(kind: .aggregate(current), bytes: Double(current.bytes)))
            }
            run = nil
        }
        let isSearching = source.isSearching
        func visit(_ child: Int32) {
            let bytes = source.totalSize(child)
            if bytes <= 0 { return }
            if Double(bytes) < minimumBytes {
                if run == nil { run = MapAggregate(parent: folder, first: child) }
                run!.append(child, bytes: bytes, count: source.totalCount(child), marks: isSearching ? source.searchMarks(of: child) : 0)
                // A run big enough to see on its own closes, so one aggregate never swallows a folder's whole tail.
                if Double(run!.bytes) >= minimumBytes * 24 { flush() }
            } else {
                flush()
                items.append(Item(kind: .node(child), bytes: Double(bytes)))
            }
        }
        if let members {
            source.forEachSibling(from: members.first, through: members.last, visit)
        } else {
            source.forEachChild(of: folder, visit)
        }
        flush()
    }
}

// MARK: - World and transform

/// Where the map is seen from: a world point (the map at zoom 1, the view's size) is at `(point − origin) × scale` in
/// the view. Doubles: at the deepest zoom a world point is a hundred-thousandth of the view.
struct MapTransform: Equatable, Sendable {
    var scale = 1.0
    var origin = CGPoint.zero

    static let identity = MapTransform()
    /// The deepest zoom: a byte of a 100 GB archive is still a few points.
    static let maximumScale = 100_000.0

    func toView(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - origin.x) * scale, y: (point.y - origin.y) * scale)
    }

    func toView(_ rect: CGRect) -> CGRect {
        CGRect(x: (rect.minX - origin.x) * scale, y: (rect.minY - origin.y) * scale, width: rect.width * scale, height: rect.height * scale)
    }

    func toWorld(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / scale + origin.x, y: point.y / scale + origin.y)
    }

    func toWorld(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX / scale + origin.x, y: rect.minY / scale + origin.y, width: rect.width / scale, height: rect.height / scale)
    }

    /// What's drawn for `other` as seen from this transform: `other`'s view points to this one's.
    func drawing(from other: MapTransform) -> CGAffineTransform {
        let ratio = scale / other.scale
        return CGAffineTransform(a: ratio, b: 0, c: 0, d: ratio, tx: (other.origin.x - origin.x) * scale, ty: (other.origin.y - origin.y) * scale)
    }

    /// Zoomed by `factor` about `point` (in the view): the world point there stays there.
    func zoomed(by factor: Double, about point: CGPoint) -> MapTransform {
        let anchor = toWorld(point)
        let scale = scale * factor
        return MapTransform(scale: scale, origin: CGPoint(x: anchor.x - point.x / scale, y: anchor.y - point.y / scale))
    }

    /// Moved by `offset` view points (a drag's).
    func panned(by offset: CGSize) -> MapTransform {
        MapTransform(scale: scale, origin: CGPoint(x: origin.x - offset.width / scale, y: origin.y - offset.height / scale))
    }

    /// Within limits for a world (and view) of `size`: zoom 1 to the deepest, and the world covering the view.
    func clamped(to size: CGSize) -> MapTransform {
        let scale = min(max(scale, 1), Self.maximumScale)
        let x = min(max(origin.x, 0), size.width - size.width / scale)
        let y = min(max(origin.y, 0), size.height - size.height / scale)
        return MapTransform(scale: scale, origin: CGPoint(x: x, y: y))
    }

    /// Showing `rect` (world) whole and centred, with a margin.
    static func fitting(_ rect: CGRect, in size: CGSize) -> MapTransform {
        guard rect.width > 0, rect.height > 0, size.width > 0, size.height > 0 else { return .identity }
        let scale = min(size.width / rect.width, size.height / rect.height) * 0.94
        return MapTransform(scale: scale, origin: CGPoint(x: rect.midX - size.width / 2 / scale, y: rect.midY - size.height / 2 / scale)).clamped(to: size)
    }
}

/// The world's layout, kept between snapshots while it holds: each container's items and world rectangles, and
/// folders' dominant fills, so a pan or zoom lays out only what's newly in view. Used under the document's lock only.
final class MapGeometry {
    enum Container: Hashable {
        case folder(Int32)
        /// A run of a folder's children: its sub-runs can start where it does, so the run is keyed by both ends.
        case run(parent: Int32, first: Int32, last: Int32)
    }

    /// What the world's layout follows: the tree (and the search's marks, which aggregates carry), its size, its root,
    /// and the unread region.
    struct Key: Equatable {
        var tree: Int
        var size: CGSize
        var root: Int32
        var pending: Int
    }

    private(set) var key: Key?
    /// Changes whenever the layout does: snapshots carry it, so the map knows when places moved.
    private(set) var version = 0
    fileprivate var levels: [Container: MapLayout.Level] = [:]
    private var fills: [Int32: UInt8] = [:]
    private var fillsKey: (tree: Int, coloring: Int)?
    private var areas: [Double] = []

    init() {}

    /// Starts over when anything the layout follows changed; folders' fills also follow `coloring`.
    func prepare(_ key: Key, coloring: Int) {
        if key != self.key {
            self.key = key
            version += 1
            levels.removeAll(keepingCapacity: true)
        }
        if fillsKey?.tree != key.tree || fillsKey?.coloring != coloring {
            fillsKey = (key.tree, coloring)
            fills.removeAll(keepingCapacity: true)
        }
    }

    /// A folder drawn as one fill: what most of it is (a walk of everything under it), once per tree and coloring.
    func fill(of folder: Int32, _ source: some MapSource) -> UInt8 {
        if let fill = fills[folder] { return fill }
        let fill = source.fill(of: folder)
        fills[folder] = fill
        return fill
    }

    /// The level's items' rectangles in `rect`, by their bytes.
    fileprivate func lay(_ level: inout MapLayout.Level, in rect: CGRect) {
        areas.removeAll(keepingCapacity: true)
        for item in level.items { areas.append(item.bytes * level.density) }
        MapLayout.strips(areas, in: rect, into: &level.rects)
    }
}

extension MapLayout {
    /// An ordered strip treemap: areas in order fill strips across the rectangle's shorter side; a strip closes when
    /// the next area would make its worst aspect ratio worse (squarified's rule, kept in order). The worst ratio of a
    /// strip of thickness `t` is `max(largest / t², t² / smallest)`, so a running minimum and maximum score each
    /// candidate in constant time: linear in the areas.
    static func strips(_ areas: [Double], in rect: CGRect, into result: inout [CGRect]) {
        result.removeAll(keepingCapacity: true)
        let columns = rect.width >= rect.height
        let length = Double(columns ? rect.height : rect.width)
        guard length > 0 else { return }
        var offset = 0.0
        var start = 0
        while start < areas.count {
            var end = start
            var sum = 0.0
            var smallest = Double.infinity
            var largest = 0.0
            var best = Double.infinity
            while end < areas.count {
                let area = areas[end]
                let candidateSum = sum + area
                let candidateSmallest = min(smallest, area)
                let candidateLargest = max(largest, area)
                let thickness = candidateSum / length
                let squared = thickness * thickness
                let worst = max(candidateLargest / squared, squared / max(candidateSmallest, .leastNonzeroMagnitude))
                if end > start, worst > best { break }
                best = worst
                sum = candidateSum
                smallest = candidateSmallest
                largest = candidateLargest
                end += 1
            }
            let thickness = sum / length
            var along = 0.0
            for index in start..<end {
                let extent = areas[index] / thickness
                if columns {
                    result.append(CGRect(x: rect.minX + offset, y: rect.minY + along, width: thickness, height: extent))
                } else {
                    result.append(CGRect(x: rect.minX + along, y: rect.minY + offset, width: extent, height: thickness))
                }
                along += extent
            }
            offset += thickness
            start = end
        }
    }
}
