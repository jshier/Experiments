import SwiftUI

// The four designs. Each takes an `InspectorState` and lays out from the tree; in the app the layout would run off
// the main actor into a published snapshot, and the views would only draw it.

/// A drawing surface: the base canvas, the overlay, and the hover tag beside the hovered rectangle.
struct DrawingArea: View {
    let state: InspectorState
    let snapshot: RectSnapshot
    var extraOverlay: AnyView?

    var body: some View {
        ZStack(alignment: .topLeading) {
            DataPalette.surface
            SnapshotCanvas(snapshot: snapshot, isolated: state.isolated)
            if let extraOverlay { extraOverlay }
            SelectionCanvas(
                rects: state.selection.compactMap { drawnRect(of: $0) },
                hovered: state.hovered.flatMap { drawnRect(of: $0) }
            )
            if let hovered = state.hovered, let r = drawnRect(of: hovered) {
                HoverTag(tree: state.tree, node: hovered, share: Double(state.tree.total[Int(hovered)]) / Double(max(state.tree.total[0], 1)))
                    .offset(x: min(r.midX + 8, 560), y: min(r.maxY - 6, 480))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.small))
    }

    /// The rectangle drawn for a node, or for its nearest drawn ancestor (an item merged into an aggregate or inside
    /// a folder too small to open shows as that region).
    func drawnRect(of node: Int32) -> CGRect? {
        var n = node
        while n >= 0 {
            if let i = snapshot.index(ofNode: n) { return snapshot.rect(i) }
            n = state.tree.parent[Int(n)]
        }
        return nil
    }
}

// MARK: - 1. Map

struct MapDesign: View {
    let state: InspectorState
    var zoom: Int32?

    var body: some View {
        let root = zoom ?? state.tree.firstBranching(from: 0)
        WindowFrame(state: state) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    MockBreadcrumb(tree: state.tree, node: root)
                    GeometryReader { geometry in
                        let snapshot = mapLayout(state.tree, root: root, in: CGRect(origin: .zero, size: geometry.size), pending: root == state.tree.firstBranching(from: 0) ? state.pendingBytes : 0)
                        DrawingArea(state: state, snapshot: snapshot)
                            .overlay(alignment: .bottom) {
                                StatusLine(state: state, snapshot: snapshot)
                                    .padding(.horizontal, Spacing.compact)
                                    .padding(.vertical, 5)
                                    .background(Color(nsColor: .windowBackgroundColor))
                                    .offset(y: 30)
                            }
                    }
                    .padding(.horizontal, Spacing.compact)
                    .padding(.bottom, 30)
                    Legend(tree: state.tree, isolated: state.isolated)
                        .padding(.horizontal, Spacing.inset)
                        .frame(height: 34)
                }
                if state.showsPane {
                    SelectionPane(tree: state.tree, selection: state.selection.sorted()) { EmptyView() }
                }
            }
        }
    }
}

// MARK: - 2. Layers

struct LayersDesign: View {
    let state: InspectorState
    var zoom: Int32?

    var body: some View {
        let root = zoom ?? state.tree.firstBranching(from: 0)
        // Rows sized to the subtree's depth, between a label's height and a comfortable target.
        let depth = (0..<state.tree.nodeCount).reduce(0) { max($0, Int(state.tree.depth[$1])) } - Int(state.tree.depth[Int(root)]) + 1
        WindowFrame(state: state) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    MockBreadcrumb(tree: state.tree, node: root)
                    GeometryReader { geometry in
                        let rowHeight = max(22, min(40, (geometry.size.height - 30) / CGFloat(depth)))
                        let snapshot = icicleLayout(state.tree, root: root, in: CGRect(origin: .zero, size: CGSize(width: geometry.size.width, height: geometry.size.height - 30)), rowHeight: rowHeight, pending: zoom == nil ? state.pendingBytes : 0)
                        VStack(spacing: Spacing.related) {
                            DrawingArea(state: state, snapshot: snapshot)
                            StatusLine(state: state, snapshot: snapshot).padding(.horizontal, Spacing.related)
                        }
                    }
                    .padding(.horizontal, Spacing.compact)
                    Legend(tree: state.tree, isolated: state.isolated)
                        .padding(.horizontal, Spacing.inset)
                        .frame(height: 34)
                }
                if state.showsPane {
                    SelectionPane(tree: state.tree, selection: state.selection.sorted()) { EmptyView() }
                }
            }
        }
    }
}

// MARK: - 3. Stream

struct StreamDesign: View {
    let state: InspectorState
    /// Bytes each `.aea` segment holds (from its root header); reading an entry decodes its segments.
    var segmentSize: Int64 = 1 << 20
    let rows = 12

    var body: some View {
        let root = state.tree.firstBranching(from: 0)
        WindowFrame(state: state) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack {
                        Text(verbatim: "Archive order · decoded bytes").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Text(verbatim: "Each row \(ByteCountFormatter.file(Int64(Double(state.tree.total[Int(root)] + state.pendingBytes) / Double(rows))))").textRole(.numeric)
                    }
                    .padding(.horizontal, Spacing.inset)
                    .frame(height: 30)
                    GeometryReader { geometry in
                        let bounds = CGRect(x: 58, y: 6, width: geometry.size.width - 66, height: geometry.size.height - 10)
                        let ribbon = ribbonLayout(state.tree, root: root, groupDepth: state.tree.depth[Int(root)] + 2, in: bounds, rows: rows, pending: state.pendingBytes, bandHeight: 18)
                        let ranges = decodeRanges(ribbon)
                        ZStack(alignment: .topLeading) {
                            DrawingArea(state: state, snapshot: ribbon.snapshot, extraOverlay: AnyView(
                                ZStack(alignment: .topLeading) {
                                    SnapshotCanvas(snapshot: ribbon.bands)
                                    DecodeOverlay(ribbon: ribbon, ranges: ranges)
                                }
                            ))
                            // Offsets down the side, in decoded bytes.
                            ForEach(0..<rows, id: \.self) { row in
                                Text(verbatim: row == 0 ? "0" : ByteCountFormatter.file(Int64(Double(row) * ribbon.bytesPerRow)))
                                    .textRole(.numeric)
                                    .frame(width: 52, alignment: .trailing)
                                    .offset(x: 0, y: ribbon.rowRects[row].minY + 3)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            StatusLine(state: state, snapshot: ribbon.snapshot)
                                .padding(.horizontal, Spacing.compact)
                                .padding(.vertical, 5)
                                .background(Color(nsColor: .windowBackgroundColor))
                                .offset(y: 30)
                        }
                    }
                    .padding(.horizontal, Spacing.compact)
                    .padding(.bottom, 30)
                    Legend(tree: state.tree, isolated: state.isolated)
                        .padding(.horizontal, Spacing.inset)
                        .frame(height: 34)
                }
                if state.showsPane {
                    let cost = decodeCost(segmentSize: segmentSize)
                    SelectionPane(tree: state.tree, selection: state.selection.sorted()) {
                        Divider()
                        VStack(alignment: .leading, spacing: Spacing.text) {
                            Text(verbatim: "Reading the selection").font(.headline)
                            Text(verbatim: "Decodes \(ByteCountFormatter.file(cost.bytes)) in \(cost.runs) runs of segments: \((Double(cost.bytes) / Double(max(state.tree.total[0], 1))).formatted(.percent.precision(.fractionLength(1)))) of the archive.").textRole(.secondary).fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: "A .tar.gz would decode \(ByteCountFormatter.file(cost.throughLast)) to reach the last one.").textRole(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    /// The selection's byte ranges, files below folders included, rounded out to segments and merged.
    func selectedRanges() -> [(Int64, Int64)] {
        let tree = state.tree
        var offset: Int64 = 0
        var ranges: [(Int64, Int64)] = []
        for node in 1..<tree.nodeCount where !tree.isFolder[node] {
            let size = tree.total[node]
            if state.selection.contains(where: { tree.isAncestor($0, of: Int32(node)) }), size > 0 {
                let start = offset / segmentSize * segmentSize
                let end = (offset + size + segmentSize - 1) / segmentSize * segmentSize
                if let last = ranges.last, last.1 >= start { ranges[ranges.count - 1].1 = max(last.1, end) } else { ranges.append((start, end)) }
            }
            offset += size
        }
        return ranges
    }

    func decodeRanges(_ ribbon: RibbonLayout) -> [(Double, Double)] {
        selectedRanges().map { (Double($0.0), Double($0.1)) }
    }

    func decodeCost(segmentSize: Int64) -> (bytes: Int64, runs: Int, throughLast: Int64) {
        let ranges = selectedRanges()
        return (ranges.reduce(0) { $0 + $1.1 - $1.0 }, ranges.count, ranges.last?.1 ?? 0)
    }
}

/// Dims what reading the selection skips, and brackets what it decodes.
struct DecodeOverlay: View {
    let ribbon: RibbonLayout
    let ranges: [(Double, Double)]

    var body: some View {
        Canvas { context, _ in
            guard !ranges.isEmpty else { return }
            var decoded = Path()
            for (start, end) in ranges {
                var row = min(Int(start / ribbon.bytesPerRow), ribbon.rows - 1)
                var s = start
                while row < ribbon.rows, s < end {
                    let rowStart = Double(row) * ribbon.bytesPerRow
                    let e = min(end, rowStart + ribbon.bytesPerRow)
                    if e > s {
                        let base = ribbon.rowRects[row]
                        let ppb = Double(base.width) / ribbon.bytesPerRow
                        let x0 = base.minX + max(s - rowStart, 0) * ppb
                        decoded.addRect(CGRect(x: x0, y: base.minY - 3, width: max((e - s) * ppb, 2), height: base.height + 6))
                    }
                    s = max(s, e)
                    row += 1
                }
            }
            var rows = Path()
            for r in ribbon.rowRects { rows.addRect(r.insetBy(dx: -1, dy: -1)) }
            var wash = context
            wash.clip(to: decoded, options: .inverse)
            wash.fill(rows, with: .color(DataPalette.surface.opacity(0.62)))
            context.stroke(decoded, with: .color(Color.accentColor), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 4. Browser

struct BrowserDesign: View {
    let state: InspectorState
    var folder: Int32?
    var expanded: Set<Int32> = []

    struct Row: Identifiable {
        var id: Int32 { node }
        var node: Int32
        var level: Int
    }

    var body: some View {
        let root = folder ?? state.tree.firstBranching(from: 0)
        WindowFrame(state: state) {
            HStack(spacing: 0) {
                sidebar(root: root)
                VStack(spacing: 0) {
                    MockBreadcrumb(tree: state.tree, node: root)
                    header
                    VStack(spacing: 0) {
                        ForEach(Array(rows(root: root).prefix(21).enumerated()), id: \.element.id) { i, row in
                            rowView(row, parentTotal: state.tree.total[Int(state.tree.parent[Int(row.node)])], striped: i % 2 == 1)
                        }
                        Spacer(minLength: 0)
                    }
                    Divider()
                    HStack {
                        if state.isStreaming {
                            StatusNote(.info, Text(verbatim: "Reading entries… \(state.tree.prefix.formatted()) so far · in archive order until reading finishes, then by size"))
                        } else {
                            Text(verbatim: "\(state.listing.count.formatted()) items · sorted by size").textRole(.numeric)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, Spacing.inset)
                    .frame(height: 28)
                }
                .background(DataPalette.surface)
                if state.showsPane {
                    SelectionPane(tree: state.tree, selection: state.selection.sorted()) { EmptyView() }
                }
            }
        }
    }

    func rows(root: Int32) -> [Row] {
        var result: [Row] = []
        func add(_ node: Int32, level: Int) {
            var children = state.tree.children(of: node).filter { state.tree.total[Int($0)] > 0 || state.tree.isFolder[Int($0)] }
            if !state.isStreaming { children.sort { state.tree.total[Int($0)] > state.tree.total[Int($1)] } }
            for child in children {
                result.append(Row(node: child, level: level))
                if expanded.contains(child) { add(child, level: level + 1) }
                if result.count > 40 { return }
            }
        }
        add(root, level: 0)
        return result
    }

    var header: some View {
        HStack(spacing: Spacing.standard) {
            Text(verbatim: "Name").frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: "Share").frame(width: 120, alignment: .leading)
            HStack(spacing: 2) {
                Text(verbatim: "Size")
                if !state.isStreaming { Image(systemName: "chevron.down").font(.caption2) }
            }
            .frame(width: 74, alignment: .trailing)
            Text(verbatim: "Items").frame(width: 64, alignment: .trailing)
            Text(verbatim: "Kind").frame(width: 104, alignment: .leading)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, Spacing.inset)
        .frame(height: 24)
        .overlay(alignment: .bottom) { Divider() }
    }

    func rowView(_ row: Row, parentTotal: Int64, striped: Bool) -> some View {
        let tree = state.tree
        let n = Int(row.node)
        let family = TypeFamily(rawValue: Int(tree.family[n]))!
        let selected = state.selection.contains(row.node)
        let growing = state.isStreaming && tree.isFolder[n] && tree.nextSibling[n] < 0
        return HStack(spacing: Spacing.standard) {
            HStack(spacing: 5) {
                Image(systemName: tree.isFolder[n] ? (expanded.contains(row.node) ? "chevron.down" : "chevron.forward") : "chevron.forward")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .opacity(tree.isFolder[n] ? 1 : 0)
                    .frame(width: 10)
                Image(systemName: tree.isFolder[n] ? "folder.fill" : "doc.fill")
                    .font(.callout)
                    .foregroundStyle(selected ? AnyShapeStyle(.white) : (tree.isFolder[n] ? AnyShapeStyle(Color.accentColor.opacity(0.75)) : AnyShapeStyle(.secondary)))
                Text(verbatim: String(tree.names[n])).font(.body).lineLimit(1).truncationMode(.middle)
            }
            .padding(.leading, CGFloat(row.level) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            SizeBar(fraction: Double(tree.total[n]) / Double(max(parentTotal, 1)), tint: selected ? .white : family.color)
                .frame(width: 120)
            HStack(spacing: 3) {
                if growing { Image(systemName: "ellipsis").font(.caption2) }
                Text(verbatim: ByteCountFormatter.file(tree.total[n])).monospacedDigit()
            }
            .font(.callout)
            .frame(width: 74, alignment: .trailing)
            Text(verbatim: tree.isFolder[n] ? Int(tree.count[n] - 1).formatted() : "—").font(.callout).monospacedDigit().frame(width: 64, alignment: .trailing)
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(family.color).frame(width: 8, height: 8)
                    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(selected ? Color.white : .clear, lineWidth: 1))
                Text(family.name).font(.caption).lineLimit(1)
            }
            .frame(width: 104, alignment: .leading)
        }
        .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, Spacing.inset)
        .frame(height: 24)
        .background(selected ? AnyShapeStyle(Color.accentColor) : (striped ? AnyShapeStyle(Color.primary.opacity(0.035)) : AnyShapeStyle(.clear)))
    }

    func sidebar(root: Int32) -> some View {
        VStack(alignment: .leading, spacing: Spacing.standard) {
            Text(verbatim: "Overview").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let snapshot = mapLayout(state.tree, root: root, in: CGRect(origin: .zero, size: geometry.size), pending: state.pendingBytes, minimumSide: 3)
                ZStack {
                    DataPalette.surface
                    SnapshotCanvas(snapshot: snapshot, drawsLabels: false)
                    SelectionCanvas(rects: state.selection.compactMap { node in
                        var n = node
                        while n >= 0 {
                            if let i = snapshot.index(ofNode: n) { return snapshot.rect(i) }
                            n = state.tree.parent[Int(n)]
                        }
                        return nil
                    })
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.small))
            }
            .frame(height: 190)
            Text(verbatim: "Kinds").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, Spacing.related)
            let total = max(state.tree.familyTotals.reduce(0, +), 1)
            VStack(alignment: .leading, spacing: Spacing.compact) {
                ForEach(TypeFamily.allCases.filter { state.tree.familyTotals[$0.rawValue] > 0 }, id: \.self) { family in
                    let share = Double(state.tree.familyTotals[family.rawValue]) / Double(total)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(family.color).frame(width: 9, height: 9)
                            Text(family.name).font(.callout)
                            Spacer()
                            Text(share, format: .percent.precision(.fractionLength(share < 0.01 ? 1 : 0))).textRole(.numeric)
                        }
                        SizeBar(fraction: share, tint: family.color)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.standard)
        .frame(width: 230)
        .frame(maxHeight: .infinity)
        .background(.regularMaterial)
        .overlay(alignment: .trailing) { Divider() }
    }
}
