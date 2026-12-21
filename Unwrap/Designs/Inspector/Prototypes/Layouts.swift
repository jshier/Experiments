import Foundation

// The four designs' layouts: pure nonisolated functions from an `ArchiveTree` to a `RectSnapshot` (a struct of arrays
// of Float32 rectangles with a fill index and the node or aggregate each stands for). Each is O(nodes) or close, and
// aggregates runs of items too small to draw, so the drawing never holds one shape per entry.

/// What a rectangle is filled with: 0–7 a `TypeFamily`, then the non-categorical fills.
enum Fill {
    static let aggregate: UInt8 = 8
    static let folder: UInt8 = 9
    /// Bytes not read yet while a stream format's entries arrive (hatched neutral).
    static let pending: UInt8 = 10
    static let count = 11
}

struct Aggregate: Sendable {
    var parent: Int32
    var count: Int32
    var bytes: Int64
    /// First and last node of the run (archive order).
    var first: Int32
    var last: Int32
}

struct DrawnLabel: Sendable {
    var x: Float32
    var y: Float32
    var width: Float32
    var height: Float32
    var text: String
    /// 0 a folder's header (on the folder band), 1 an item's name (on its fill), 2 an aggregate's count.
    var style: UInt8
}

/// One layout's geometry. `node[i] >= 0` is a tree node; `node[i] < 0` is aggregate `-1 - node[i]`.
struct RectSnapshot: Sendable {
    var x: [Float32] = []
    var y: [Float32] = []
    var width: [Float32] = []
    var height: [Float32] = []
    var fill: [UInt8] = []
    var node: [Int32] = []
    var aggregates: [Aggregate] = []
    var labels: [DrawnLabel] = []
    /// Entries covered by aggregates (the status line's "N smaller items").
    var aggregatedEntries = 0

    var count: Int { x.count }

    mutating func add(_ r: CGRect, fill f: UInt8, node n: Int32) {
        x.append(Float32(r.minX))
        y.append(Float32(r.minY))
        width.append(Float32(r.width))
        height.append(Float32(r.height))
        fill.append(f)
        node.append(n)
    }

    func rect(_ i: Int) -> CGRect {
        CGRect(x: CGFloat(x[i]), y: CGFloat(y[i]), width: CGFloat(width[i]), height: CGFloat(height[i]))
    }

    /// The topmost rectangle under a point (later rectangles draw above earlier ones). A real build keeps a grid or
    /// the layout's own order (rows, strips) for a binary search; a linear scan is fine for a prototype.
    func hit(_ p: CGPoint) -> Int? {
        for i in stride(from: count - 1, through: 0, by: -1) where rect(i).contains(p) { return i }
        return nil
    }

    func index(ofNode n: Int32) -> Int? {
        node.lastIndex(of: n)
    }
}

/// Items laid out in a folder after small runs are merged: a node, or an aggregate.
private struct Item {
    var node: Int32
    var bytes: Double
    var aggregate: Aggregate?
}

/// Siblings in archive order, with consecutive items under `minimumBytes` merged into aggregates (order kept: a run
/// takes the place of its first member).
private func mergedChildren(_ tree: ArchiveTree, of folder: Int32, minimumBytes: Double) -> [Item] {
    var items: [Item] = []
    var run: Aggregate?
    func flush() {
        guard let r = run else { return }
        if r.count == 1 {
            items.append(Item(node: r.first, bytes: Double(r.bytes)))
        } else {
            items.append(Item(node: -1, bytes: Double(r.bytes), aggregate: r))
        }
        run = nil
    }
    var child = tree.firstChild[Int(folder)]
    while child >= 0 {
        let bytes = Double(tree.total[Int(child)])
        if bytes <= 0 {
            // Zero-byte items have no area: the list and the folder's counts carry them.
        } else if bytes < minimumBytes {
            if run == nil { run = Aggregate(parent: folder, count: 0, bytes: 0, first: child, last: child) }
            run!.count += tree.count[Int(child)]
            run!.bytes += tree.total[Int(child)]
            run!.last = child
            if Double(run!.bytes) >= minimumBytes * 24 { flush() }
        } else {
            flush()
            items.append(Item(node: child, bytes: bytes))
        }
        child = tree.nextSibling[Int(child)]
    }
    flush()
    return items
}

// MARK: - Strip treemap (Map, the Browser's overview)

/// Ordered strip treemap (Bederson, Shneiderman & Wattenberg 2002): items in archive order fill strips across the
/// rectangle's shorter side, a strip closing when adding the next item would worsen its average aspect ratio.
/// Appending items changes only the last strip.
func stripRects(_ areas: [Double], in r: CGRect) -> [CGRect] {
    let columns = r.width >= r.height
    let length = Double(columns ? r.height : r.width)
    var result: [CGRect] = []
    result.reserveCapacity(areas.count)
    var offset = 0.0
    var i = 0
    while i < areas.count {
        var j = i
        var sum = 0.0
        var best = Double.infinity
        while j < areas.count {
            let candidate = sum + areas[j]
            let thickness = candidate / length
            var aspects = 0.0
            for k in i...j {
                let extent = areas[k] / thickness
                aspects += max(extent / thickness, thickness / extent)
            }
            let average = aspects / Double(j - i + 1)
            if j > i, average > best { break }
            best = average
            sum = candidate
            j += 1
        }
        let thickness = sum / length
        var along = 0.0
        for k in i..<j {
            let extent = areas[k] / thickness
            if columns {
                result.append(CGRect(x: r.minX + offset, y: r.minY + along, width: thickness, height: extent))
            } else {
                result.append(CGRect(x: r.minX + along, y: r.minY + offset, width: extent, height: thickness))
            }
            along += extent
        }
        offset += thickness
        i = j
    }
    return result
}

/// The Map: a nested ordered strip treemap from `root`. Folders large enough get a header band with their name; items
/// under `minimumSide`² points are merged into "N smaller items". `pending` bytes (a stream format's unread part,
/// estimated from the archive's read progress) take a hatched region at the end, so the scale is right from the first
/// entry and items don't shrink as the rest arrives.
func mapLayout(_ tree: ArchiveTree, root: Int32, in bounds: CGRect, pending: Int64 = 0, minimumSide: Double = 5) -> RectSnapshot {
    var out = RectSnapshot()
    let minimumArea = minimumSide * minimumSide

    func gapInset(_ r: CGRect) -> CGRect {
        let g: CGFloat = min(r.width, r.height) > 28 ? 1 : 0.5
        return r.insetBy(dx: g, dy: g)
    }

    func place(_ node: Int32, in r: CGRect, isRoot: Bool) {
        if !tree.isFolder[Int(node)] {
            let f = gapInset(r)
            if f.width >= 1, f.height >= 1 { out.add(f, fill: tree.family[Int(node)], node: node) }
            if f.width > 70, f.height > 30 { out.labels.append(label(f, String(tree.names[Int(node)]), style: 1)) }
            return
        }
        var inner = r
        if !isRoot {
            let frame = gapInset(r)
            if frame.width < 10 || frame.height < 10 {
                // Too small to show its insides: one fill in its dominant family.
                if frame.width >= 1, frame.height >= 1 { out.add(frame, fill: tree.family[Int(node)], node: node) }
                return
            }
            out.add(frame, fill: Fill.folder, node: node)
            // Headers only for large folders a few levels down: a chain of headers (Platforms › … › SDKs) buries
            // the fills, and the breadcrumb and hover name the rest.
            let relativeDepth = Int(tree.depth[Int(node)]) - Int(tree.depth[Int(root)])
            if relativeDepth <= 3, frame.height > 70, frame.width > 90 {
                out.labels.append(label(CGRect(x: frame.minX + 4, y: frame.minY, width: frame.width - 8, height: 16), String(tree.names[Int(node)]), style: 0))
                inner = CGRect(x: frame.minX + 2, y: frame.minY + 16, width: frame.width - 4, height: frame.height - 18)
            } else {
                inner = frame.insetBy(dx: 2, dy: 2)
            }
        }
        let total = Double(tree.total[Int(node)]) + (isRoot ? Double(pending) : 0)
        guard total > 0, inner.width > 0, inner.height > 0 else { return }
        let scale = Double(inner.width * inner.height) / total
        var items = mergedChildren(tree, of: node, minimumBytes: minimumArea / scale)
        if isRoot, pending > 0 { items.append(Item(node: -2, bytes: Double(pending))) }
        let rects = stripRects(items.map { $0.bytes * scale }, in: inner)
        for (item, rect) in zip(items, rects) {
            if let aggregate = item.aggregate {
                let f = gapInset(rect)
                let index = Int32(out.aggregates.count)
                out.aggregates.append(aggregate)
                out.aggregatedEntries += Int(aggregate.count)
                if f.width >= 1, f.height >= 1 { out.add(f, fill: Fill.aggregate, node: -1 - index) }
                if f.width > 64, f.height > 30 { out.labels.append(label(f, "\(aggregate.count.formatted()) smaller items", style: 2)) }
            } else if item.node == -2 {
                let f = gapInset(rect)
                out.add(f, fill: Fill.pending, node: Int32.min)
            } else {
                place(item.node, in: rect, isRoot: false)
            }
        }
    }

    place(root, in: bounds, isRoot: true)
    return out
}

private func label(_ r: CGRect, _ text: String, style: UInt8) -> DrawnLabel {
    DrawnLabel(x: Float32(r.minX), y: Float32(r.minY), width: Float32(r.width), height: Float32(r.height), text: text, style: style)
}

// MARK: - Icicle (Layers)

/// The Layers design: depth rows from `root`, width by size, siblings in archive order. Folders take the folder fill
/// (their row is a band), files their family; children narrower than `minimumWidth` merge into aggregates and aren't
/// descended into. Hit testing is a row lookup and a binary search along it.
func icicleLayout(_ tree: ArchiveTree, root: Int32, in bounds: CGRect, rowHeight: CGFloat = 24, pending: Int64 = 0, minimumWidth: Double = 3) -> RectSnapshot {
    var out = RectSnapshot()
    let rows = Int(bounds.height / rowHeight)
    let total = Double(tree.total[Int(root)] + pending)
    guard total > 0 else { return out }
    let pointsPerByte = Double(bounds.width) / total

    func cell(_ x: Double, _ w: Double, _ row: Int) -> CGRect {
        CGRect(x: bounds.minX + x, y: bounds.minY + CGFloat(row) * rowHeight, width: w, height: rowHeight)
            .insetBy(dx: w > 6 ? 1 : 0.5, dy: 1)
    }

    func place(_ node: Int32, x: Double, row: Int) {
        let w = Double(tree.total[Int(node)]) * pointsPerByte
        let r = cell(x, w, row)
        let folder = tree.isFolder[Int(node)]
        if r.width >= 0.5 { out.add(r, fill: folder ? Fill.folder : tree.family[Int(node)], node: node) }
        // A folder's band carries its dominant family as a 3 pt underline, so the upper rows say where each kind lives.
        if folder, r.width >= 2, tree.total[Int(node)] > 0 {
            out.add(CGRect(x: r.minX, y: r.maxY - 3, width: r.width, height: 3), fill: tree.family[Int(node)], node: node)
        }
        if r.width > 44 { out.labels.append(label(r, String(tree.names[Int(node)]), style: folder ? 0 : 1)) }
        guard folder, row + 1 < rows else { return }
        var cx = x
        for item in mergedChildren(tree, of: node, minimumBytes: minimumWidth / pointsPerByte) {
            let cw = item.bytes * pointsPerByte
            if let aggregate = item.aggregate {
                let index = Int32(out.aggregates.count)
                out.aggregates.append(aggregate)
                out.aggregatedEntries += Int(aggregate.count)
                let ar = cell(cx, cw, row + 1)
                if ar.width >= 0.5 { out.add(ar, fill: Fill.aggregate, node: -1 - index) }
                if ar.width > 70 { out.labels.append(label(ar, "\(aggregate.count.formatted()) smaller", style: 2)) }
            } else {
                place(item.node, x: cx, row: row + 1)
            }
            cx += cw
        }
    }

    place(root, x: 0, row: 0)
    if pending > 0 {
        let x = Double(tree.total[Int(root)]) * pointsPerByte
        out.add(CGRect(x: bounds.minX + x + 1, y: bounds.minY + 1, width: Double(bounds.width) - x - 2, height: Double(bounds.height) - 2), fill: Fill.pending, node: Int32.min)
    }
    return out
}

// MARK: - Byte ribbon (Stream)

/// The Stream design's geometry: the archive's decoded bytes in archive order, folded into rows like text (each row
/// a fixed number of bytes), entries as runs along it. Small consecutive entries merge into aggregates. `bands`
/// holds the top-level folders' spans, drawn under each row.
struct RibbonLayout: Sendable {
    var snapshot = RectSnapshot()
    var bands = RectSnapshot()
    var rows = 0
    var bytesPerRow = 0.0
    var rowRects: [CGRect] = []
}

func ribbonLayout(_ tree: ArchiveTree, root: Int32, groupDepth: UInt8, in bounds: CGRect, rows: Int, pending: Int64 = 0, minimumWidth: Double = 2.5, bandHeight: CGFloat = 13, rowGap: CGFloat = 7) -> RibbonLayout {
    var layout = RibbonLayout()
    layout.rows = rows
    let total = Double(tree.total[Int(root)] + pending)
    layout.bytesPerRow = total / Double(rows)
    let rowPitch = bounds.height / CGFloat(rows)
    let barHeight = rowPitch - bandHeight - rowGap
    let pointsPerByte = Double(bounds.width) / layout.bytesPerRow
    for row in 0..<rows {
        layout.rowRects.append(CGRect(x: bounds.minX, y: bounds.minY + CGFloat(row) * rowPitch, width: bounds.width, height: barHeight))
    }
    let bytesPerRow = layout.bytesPerRow
    let rowRects = layout.rowRects

    /// The span [start, end) bytes, wrapped across rows. Walks rows by index, so a start that rounds onto a row's end
    /// can't stall.
    func spans(_ start: Double, _ end: Double, band: Bool) -> [CGRect] {
        var result: [CGRect] = []
        var row = min(Int(start / bytesPerRow), rows - 1)
        var s = start
        while row < rows, s < end {
            let rowStart = Double(row) * bytesPerRow
            let e = row == rows - 1 ? end : min(end, rowStart + bytesPerRow)
            if e > s {
                let base = rowRects[row]
                let x0 = max(s - rowStart, 0) * pointsPerByte
                let x1 = min((e - rowStart) * pointsPerByte, Double(base.width))
                let y = band ? base.maxY + 2 : base.minY
                let h = band ? bandHeight - 3 : base.height
                if x1 > x0 { result.append(CGRect(x: base.minX + x0, y: y, width: x1 - x0, height: h)) }
            }
            s = max(s, e)
            row += 1
        }
        return result
    }

    // Files in archive order, small runs merged.
    var offset = 0.0
    var run: Aggregate?
    var runStart = 0.0
    func flush() {
        guard let r = run else { return }
        let index = Int32(layout.snapshot.aggregates.count)
        layout.snapshot.aggregates.append(r)
        layout.snapshot.aggregatedEntries += Int(r.count)
        for s in spans(runStart, runStart + Double(r.bytes), band: false) {
            layout.snapshot.add(s.insetBy(dx: s.width > 3 ? 0.5 : 0, dy: 0), fill: r.count == 1 ? tree.family[Int(r.first)] : Fill.aggregate, node: r.count == 1 ? r.first : -1 - index)
        }
        run = nil
    }
    let minimumBytes = minimumWidth / pointsPerByte
    var groupStart: [(node: Int32, start: Double)] = []
    for node in 1..<tree.nodeCount where tree.isAncestor(root, of: Int32(node)) {
        if tree.depth[node] == groupDepth, tree.isFolder[node] { groupStart.append((Int32(node), offset)) }
        guard !tree.isFolder[node] else { continue }
        let bytes = Double(tree.total[node])
        guard bytes > 0 else { continue }
        if bytes < minimumBytes {
            if run == nil { run = Aggregate(parent: tree.parent[node], count: 0, bytes: 0, first: Int32(node), last: Int32(node)); runStart = offset }
            run!.count += 1
            run!.bytes += Int64(bytes)
            run!.last = Int32(node)
            if Double(run!.bytes) >= minimumBytes * 6 { flush() }
        } else {
            flush()
            for s in spans(offset, offset + bytes, band: false) {
                layout.snapshot.add(s.insetBy(dx: s.width > 3 ? 0.5 : 0, dy: 0), fill: tree.family[node], node: Int32(node))
            }
            if bytes * pointsPerByte > 110, let first = spans(offset, offset + bytes, band: false).max(by: { $0.width < $1.width }) {
                layout.snapshot.labels.append(label(first, String(tree.names[node]), style: 1))
            }
        }
        offset += bytes
    }
    flush()
    if pending > 0 {
        for s in spans(offset, total, band: false) { layout.snapshot.add(s, fill: Fill.pending, node: Int32.min) }
    }
    // Folder bands: alternating shades so neighbours read as separate.
    for (i, group) in groupStart.enumerated() {
        let start = group.start
        let end = start + Double(tree.total[Int(group.node)])
        guard end > start else { continue }
        for s in spans(start, end, band: true) {
            layout.bands.add(s.insetBy(dx: s.width > 3 ? 0.5 : 0, dy: 0), fill: i % 2 == 0 ? Fill.folder : Fill.aggregate, node: group.node)
            if s.width > 60 { layout.bands.labels.append(label(s, String(tree.names[Int(group.node)]), style: 0)) }
        }
    }
    return layout
}
