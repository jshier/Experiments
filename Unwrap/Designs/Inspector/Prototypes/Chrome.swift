import SwiftUI

// What the four designs share: the drawing (one Canvas, one batched path per fill), the selection and hover overlay
// (a second Canvas), the legend, the inspector pane, the hover tag, and a mock of the window's toolbar (ImageRenderer
// can't draw NSToolbar or AppKit-backed controls, so the chrome is drawn with plain shapes for the renders).

/// The state a render shows. In the app the snapshot comes from a poll and selection/hover from the feature's state.
struct InspectorState {
    var tree: ArchiveTree
    /// Entries read so far ÷ entries (1 when complete).
    var progress: Double
    var selection: Set<Int32> = []
    var hovered: Int32?
    var showsPane = false
    var isolated: TypeFamily?

    var isStreaming: Bool { progress < 1 }
    var listing: Listing { tree.listing }
    /// The stream's unread bytes, estimated from the archive's read progress (a stream format knows its own size).
    var pendingBytes: Int64 {
        guard isStreaming else { return 0 }
        let read = Double(tree.total[0])
        return Int64(read / max(progress, 0.01) - read)
    }
}

// MARK: - Fills

func fillColor(_ fill: UInt8) -> Color {
    switch fill {
    case 0..<8: TypeFamily(rawValue: Int(fill))!.color
    case Fill.aggregate: DataPalette.aggregate
    case Fill.folder: DataPalette.folder
    default: DataPalette.neutral
    }
}

/// The base layer: every rectangle of a fill in one path, so a frame costs `Fill.count` fills whatever the entry
/// count. Labels are resolved only where they fit. `isolated` dims every other family to the neutral.
struct SnapshotCanvas: View {
    let snapshot: RectSnapshot
    var isolated: TypeFamily?
    var drawsLabels = true

    var body: some View {
        Canvas(opaque: false) { context, _ in
            var paths = [Path](repeating: Path(), count: Fill.count)
            for i in 0..<snapshot.count {
                let r = snapshot.rect(i)
                var f = snapshot.fill[i]
                if let isolated, f < 8, Int(f) != isolated.rawValue { f = Fill.aggregate }
                if min(r.width, r.height) >= 14 {
                    paths[Int(f)].addRoundedRect(in: r, cornerSize: CGSize(width: Radius.small, height: Radius.small))
                } else {
                    paths[Int(f)].addRect(r)
                }
            }
            // Folders first: their bands sit under their children.
            context.fill(paths[Int(Fill.folder)], with: .color(fillColor(Fill.folder)))
            for f in 0...Int(Fill.aggregate) {
                context.fill(paths[f], with: .color(fillColor(UInt8(f))))
            }
            // Aggregates sit close to the folder band's tone: a hairline of the neutral marks them as regions.
            context.stroke(paths[Int(Fill.aggregate)], with: .color(DataPalette.neutral.opacity(0.8)), lineWidth: 0.5)
            // Unread bytes: the neutral, hatched at 45°.
            let pending = paths[Int(Fill.pending)]
            if !pending.isEmpty {
                context.fill(pending, with: .color(DataPalette.neutral.opacity(0.35)))
                var hatch = Path()
                let b = pending.boundingRect
                var x = b.minX - b.height
                while x < b.maxX {
                    hatch.move(to: CGPoint(x: x, y: b.maxY))
                    hatch.addLine(to: CGPoint(x: x + b.height, y: b.minY))
                    x += 7
                }
                var clipped = context
                clipped.clip(to: pending)
                clipped.stroke(hatch, with: .color(DataPalette.neutral), lineWidth: 1)
            }
            guard drawsLabels else { return }
            for l in snapshot.labels {
                let r = CGRect(x: CGFloat(l.x), y: CGFloat(l.y), width: CGFloat(l.width), height: CGFloat(l.height))
                drawLabel(context, l.text, in: r, style: l.style)
            }
        }
    }
}

/// A label on a fill: on folder bands it's plain text; on a data fill it sits on a surface pill, since text never
/// takes a data color and a fill's own hue can't promise contrast.
func drawLabel(_ context: GraphicsContext, _ text: String, in r: CGRect, style: UInt8) {
    let font: Font = style == 0 ? .caption.weight(.medium) : .caption2
    let ink: Color = style == 2 ? .secondary : .primary
    var resolved = context.resolve(Text(verbatim: text).font(font).foregroundStyle(ink))
    // One line, whole or not at all: a wrapped or clipped name reads worse than none (hover names it).
    let size = resolved.measure(in: CGSize(width: 10_000, height: 40))
    guard size.width <= r.width - 10, r.height >= size.height + 2 else { return }
    resolved.shading = .color(ink)
    let origin = CGPoint(x: r.minX + 5, y: r.minY + (style == 0 ? (min(r.height, 16) - size.height) / 2 : 4))
    let box = CGRect(origin: origin, size: CGSize(width: min(size.width, r.width - 10), height: size.height))
    if style != 0 {
        let pill = box.insetBy(dx: -3, dy: -1)
        context.fill(Path(roundedRect: pill, cornerRadius: Radius.small), with: .color(DataPalette.surface.opacity(0.88)))
    }
    context.draw(resolved, in: box)
}

/// The overlay: selection outlines (primary ink with a surface ring inside, visible on any fill) and the hovered
/// item's outline. Redrawn alone when the pointer moves.
struct SelectionCanvas: View {
    let rects: [CGRect]
    var hovered: CGRect?

    var body: some View {
        Canvas { context, _ in
            for r in rects {
                let outer = r.insetBy(dx: -1, dy: -1)
                context.stroke(Path(roundedRect: outer, cornerRadius: Radius.small), with: .color(DataPalette.selectionInk), lineWidth: 2)
                context.stroke(Path(roundedRect: r.insetBy(dx: 1, dy: 1), cornerRadius: Radius.small), with: .color(DataPalette.surface), lineWidth: 1.5)
            }
            if let hovered {
                context.stroke(Path(roundedRect: hovered.insetBy(dx: -0.5, dy: -0.5), cornerRadius: Radius.small), with: .color(DataPalette.selectionInk.opacity(0.55)), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Window chrome mock

struct MockToolbar: View {
    let title: String
    let subtitle: Text
    var selectionCount = 0
    var colorBy = 0
    var search = ""

    var body: some View {
        HStack(spacing: Spacing.standard) {
            HStack(spacing: 8) {
                Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 12, height: 12)
                Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 12, height: 12)
                Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25)).frame(width: 12, height: 12)
            }
            .padding(.trailing, Spacing.compact)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.headline).lineLimit(1)
                subtitle.textRole(.numeric).lineLimit(1)
            }
            Spacer(minLength: Spacing.standard)
            MockSegmented(labels: ["Type", "Compression"], selected: colorBy, caption: "Color by")
            MockButton(
                title: selectionCount > 0 ? "Extract \(selectionCount.formatted()) Items" : "Extract All",
                symbol: "arrow.down.doc",
                prominent: selectionCount > 0
            )
            MockSearchField(text: search)
        }
        .padding(.horizontal, Spacing.standard + 4)
        .frame(height: 52)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct MockButton: View {
    let title: String
    var symbol: String?
    var prominent = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.callout) }
            Text(verbatim: title).font(.callout.weight(prominent ? .semibold : .regular))
        }
        .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7).fill(prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary)))
    }
}

struct MockSegmented: View {
    let labels: [String]
    let selected: Int
    var caption: String?

    var body: some View {
        HStack(spacing: Spacing.related) {
            if let caption { Text(verbatim: caption).textRole(.secondary) }
            HStack(spacing: 2) {
                ForEach(labels.indices, id: \.self) { i in
                    Text(verbatim: labels[i])
                        .font(.callout)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 5).fill(i == selected ? AnyShapeStyle(DataPalette.surface) : AnyShapeStyle(.clear)).shadow(color: .black.opacity(i == selected ? 0.15 : 0), radius: 1, y: 0.5))
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(.quaternary))
        }
    }
}

struct MockSearchField: View {
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.callout)
            Text(verbatim: text.isEmpty ? "Search" : text).font(.callout).foregroundStyle(text.isEmpty ? .tertiary : .primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .frame(width: 170, height: 26)
        .background(RoundedRectangle(cornerRadius: 7).fill(.quaternary))
    }
}

struct MockBreadcrumb: View {
    let tree: ArchiveTree
    let node: Int32

    var body: some View {
        HStack(spacing: 4) {
            let path = tree.path(of: node).dropFirst()
            ForEach(Array(path.enumerated()), id: \.offset) { i, n in
                if i > 0 { Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(.tertiary) }
                Image(systemName: "folder.fill").font(.caption).foregroundStyle(.secondary)
                Text(verbatim: String(tree.names[Int(n)])).font(.callout).foregroundStyle(i == path.count - 1 ? .primary : .secondary).lineLimit(1)
            }
            Spacer(minLength: Spacing.standard)
            Text(verbatim: "\(ByteCountFormatter.file(tree.total[Int(node)])) · \(Int(tree.count[Int(node)] - 1).formatted()) items")
                .textRole(.numeric)
        }
        .padding(.horizontal, Spacing.inset)
        .frame(height: 30)
    }
}

// MARK: - Legend

/// Every family with its share; clicking one isolates it (the others dim to the neutral). Families with no bytes are
/// left out.
struct Legend: View {
    let tree: ArchiveTree
    var isolated: TypeFamily?

    var body: some View {
        // Shares drop out before names wrap (a narrow window, the pane open); the pane and hover keep them.
        ViewThatFits(in: .horizontal) {
            entries(showsShares: true)
            entries(showsShares: false)
        }
    }

    func entries(showsShares: Bool) -> some View {
        let total = max(tree.familyTotals.reduce(0, +), 1)
        return HStack(spacing: Spacing.standard) {
            ForEach(TypeFamily.allCases.filter { tree.familyTotals[$0.rawValue] > 0 }, id: \.self) { family in
                let share = Double(tree.familyTotals[family.rawValue]) / Double(total)
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(isolated == nil || isolated == family ? family.color : DataPalette.aggregate).frame(width: 10, height: 10)
                    Text(family.name).font(.caption).foregroundStyle(isolated == nil || isolated == family ? .primary : .tertiary)
                    if showsShares {
                        Text(share, format: .percent.precision(.fractionLength(share < 0.01 ? 1 : 0))).textRole(.numeric)
                    }
                }
                .fixedSize()
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).strokeBorder(isolated == family ? Color.primary.opacity(0.5) : .clear))
            }
            Spacer(minLength: 0)
        }
    }
}

/// The line under the drawing: totals, what's aggregated, and the stream's progress.
struct StatusLine: View {
    let state: InspectorState
    let snapshot: RectSnapshot

    var body: some View {
        HStack(spacing: Spacing.standard) {
            if state.isStreaming {
                StatusNote(.info, Text(verbatim: "Reading entries… \(state.tree.prefix.formatted()) so far, \(state.progress.formatted(.percent.precision(.fractionLength(0)))) of the archive"))
            } else {
                Text(verbatim: "\(state.listing.count.formatted()) items · \(ByteCountFormatter.file(state.tree.total[0]))").textRole(.numeric)
            }
            Spacer()
            if snapshot.aggregatedEntries > 0 {
                Text(verbatim: "\(snapshot.aggregatedEntries.formatted()) smaller items grouped · zoom to see them").textRole(.secondary)
            }
        }
    }
}

// MARK: - Hover tag and inspector pane

/// Name and size only (exact numbers live in the pane), near the pointer.
struct HoverTag: View {
    let tree: ArchiveTree
    let node: Int32
    let share: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: String(tree.names[Int(node)])).font(.callout.weight(.semibold)).lineLimit(1)
            Text(verbatim: "\(ByteCountFormatter.file(tree.total[Int(node)])) · \(share.formatted(.percent.precision(.fractionLength(1)))) of the archive\(tree.isFolder[Int(node)] ? " · \(Int(tree.count[Int(node)] - 1).formatted()) items" : "")")
                .textRole(.numeric)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor)).shadow(color: .black.opacity(0.18), radius: 6, y: 2))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
        .fixedSize()
    }
}

/// The inspector pane for the selection: the exact numbers, each item, and the extract action.
struct SelectionPane<Extra: View>: View {
    let tree: ArchiveTree
    let selection: [Int32]
    @ViewBuilder var extra: Extra

    var body: some View {
        let bytes = selection.reduce(Int64(0)) { $0 + tree.total[Int($1)] }
        let entries = selection.reduce(0) { $0 + Int(tree.count[Int($1)]) }
        VStack(alignment: .leading, spacing: Spacing.standard) {
            VStack(alignment: .leading, spacing: Spacing.text) {
                Text(verbatim: "\(selection.count) Items Selected").font(.headline)
                Text(verbatim: "\(entries.formatted()) entries with folders' contents").textRole(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: Spacing.standard, verticalSpacing: Spacing.text) {
                row("Size", ByteCountFormatter.file(bytes))
                row("Exact", "\(bytes.formatted()) bytes")
                row("Share", (Double(bytes) / Double(max(tree.total[0], 1))).formatted(.percent.precision(.fractionLength(1))))
            }
            Divider()
            VStack(alignment: .leading, spacing: Spacing.related) {
                ForEach(selection, id: \.self) { node in
                    HStack(spacing: Spacing.compact) {
                        Image(systemName: tree.isFolder[Int(node)] ? "folder.fill" : "doc.fill")
                            .font(.caption)
                            .foregroundStyle(tree.isFolder[Int(node)] ? AnyShapeStyle(.secondary) : AnyShapeStyle(TypeFamily(rawValue: Int(tree.family[Int(node)]))!.color))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: String(tree.names[Int(node)])).font(.callout).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: ByteCountFormatter.file(tree.total[Int(node)])).textRole(.numeric)
                        }
                    }
                }
            }
            extra
            Spacer(minLength: 0)
            MockButton(title: "Extract \(selection.count) Items…", symbol: "arrow.down.doc", prominent: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(Spacing.inset)
        .frame(width: 270)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background)
        .overlay(alignment: .leading) { Divider() }
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: name).textRole(.secondary)
            Text(verbatim: value).font(.callout).monospacedDigit()
        }
    }
}

extension ByteCountFormatter {
    static func file(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }
}

/// A design's whole window: the toolbar mock above, the design's content below.
struct WindowFrame<Content: View>: View {
    let state: InspectorState
    var colorBy = 0
    var search = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            MockToolbar(
                title: state.listing.title,
                subtitle: Text(verbatim: state.isStreaming
                    ? "\(state.tree.prefix.formatted()) items so far · \(ByteCountFormatter.file(state.tree.total[0]))"
                    : "\(state.listing.count.formatted()) items · \(ByteCountFormatter.file(state.tree.total[0]))"),
                selectionCount: state.selection.count,
                colorBy: colorBy,
                search: search
            )
            content
        }
        .frame(width: 1100, height: 720)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
