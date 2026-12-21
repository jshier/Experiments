import os
import SwiftUI

// The map's drawing: an opaque base layer that redraws only when a new snapshot lands or the view's transform moves (an
// `Equatable` view keyed by the snapshot's version and the drawing transform, outside any `TimelineView`), an overlay
// for hover, selection and isolation that redraws on those alone, and a `TimelineView` that exists only while a
// re-scale (the expected size corrected, at zoom 1) animates between two snapshots. Between snapshots a zoom or pan
// draws the last one moved and scaled: an affine transform, no path rebuilt.
// Drawing is a few fills per palette entry (`MapSnapshot.cells`: interiors, then borders), never a shape or view per
// entry.

extension MapSnapshot: Equatable {
    /// Two snapshots are the same drawing when they're the same layout: the version changes with every layout.
    static func ==(lhs: MapSnapshot, rhs: MapSnapshot) -> Bool {
        lhs.version == rhs.version
    }
}

/// The inspector's intervals for Instruments' os_signpost instrument: `Layout` (off the main actor), `Apply` and `Draw`
/// (on it), so a slow frame can be laid against what the map did in it.
enum MapSignposts {
    static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "com.jonshier.Unwrap", category: "inspection")
}

/// The color of each `MapFill`.
enum MapPalette {
    /// The compression buckets' colors, each its bucket's middle ratio on `DataPalette.compression(ratio:)`.
    private static let compressionRatios = [0.075, 0.225, 0.375, 0.525, 0.675, 0.85, 1.0]

    /// Folders' bands first: everything else lies inside one, and fills never overlap each other.
    static let drawingOrder = [Int(MapFill.folder)] + (0..<MapFill.count).filter { $0 != Int(MapFill.folder) }

    /// The setting that draws the data colors in high dynamic range (off by default; ``EnvironmentValues/usesHDRColors``).
    static let usesHDRKey = "MapUsesHDRColors"

    /// A fill's color, brighter in HDR where it carries hue: the families a full stop, the compression steps in
    /// proportion to their distance from the neutral midpoint, the neutrals (Other, folders, aggregates, the midpoint)
    /// not at all, since brightening gray would only make it glare.
    static func color(_ fill: Int) -> HDRAdaptiveColor {
        switch fill {
        case 0..<TypeFamily.other.rawValue: TypeFamily.allCases[fill].color.enableHDRIfNecessary()
        case TypeFamily.other.rawValue: TypeFamily.other.color.enableHDRIfNecessary(stops: 0)
        case Int(MapFill.aggregate): DataPalette.aggregate.enableHDRIfNecessary(stops: 0)
        case Int(MapFill.folder): DataPalette.folder.enableHDRIfNecessary(stops: 0)
        case Int(MapFill.pending): DataPalette.surface.enableHDRIfNecessary(stops: 0)
        default: compression(fill)
        }
    }

    private static func compression(_ fill: Int) -> HDRAdaptiveColor {
        let ratio = compressionRatios[min(fill - Int(MapFill.firstCompression), compressionRatios.count - 1)]
        return DataPalette.compression(ratio: ratio).enableHDRIfNecessary(stops: Color.hdrStops * max(0, 1 - ratio))
    }
}

/// Where the map is seen from, on the main actor: the pane's gestures move it, and only the map's canvases read it, so
/// a frame of a zoom or pan redraws the map, not the pane around it.
@MainActor @Observable
final class MapViewport {
    var transform = MapTransform.identity
    /// The view's size (the world's).
    private(set) var size = CGSize.zero

    /// A new size: at zoom 1 the map fills it; zoomed in, the same part of the world stays in view (the next layout
    /// moves places, and the pane keeps the item at the centre where it was).
    func resize(to newSize: CGSize) {
        defer { size = newSize }
        guard size.width > 0, size.height > 0, newSize != size, transform != .identity else { return }
        let x = transform.origin.x * newSize.width / size.width
        let y = transform.origin.y * newSize.height / size.height
        transform = MapTransform(scale: transform.scale, origin: CGPoint(x: x, y: y)).clamped(to: newSize)
    }

    /// How `snapshot`, made for another transform or size, is drawn now: moved and scaled to this transform, or, while
    /// the view is being resized, stretched to the new size.
    func drawing(for snapshot: MapSnapshot) -> CGAffineTransform {
        let made = snapshot.viewSize
        guard made.width > 0, made.height > 0, size.width > 0, size.height > 0 else { return .identity }
        guard made == size else { return CGAffineTransform(scaleX: size.width / made.width, y: size.height / made.height) }
        return transform.drawing(from: snapshot.transform)
    }
}

/// The map: base layer, overlay, and the animation between layouts.
struct MapView: View {
    let snapshot: MapSnapshot
    let viewport: MapViewport
    let hovered: Int?
    /// Rectangle indices of the selected nodes in `snapshot`.
    let selected: [Int]
    let isolatedFill: UInt8?

    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.usesHDRColors) private var usesHDR
    @State private var transition: MapTransition?

    var body: some View {
        let drawing = viewport.drawing(for: snapshot)
        ZStack(alignment: .topLeading) {
            // Always in the hierarchy, drawing each snapshot as it lands: an animation covers it rather than replacing
            // it, so when one ends nothing is rebuilt (swapping the canvas back in cost a 6.9 ms first draw, against
            // 1.1–1.6 ms for a snapshot landing in a canvas that exists).
            MapBaseLayer(snapshot: snapshot, drawing: drawing, usesHDR: usesHDR)
                .equatable()
            if let transition, viewport.transform == .identity {
                TimelineView(.animation) { timeline in
                    MapTransitionCanvas(transition: transition, date: timeline.date, reducesMotion: reducesMotion, usesHDR: usesHDR)
                }
                .task(id: transition.id) {
                    // Ends the timeline when the animation does: no frames are drawn once the map is still.
                    try? await Task.sleep(for: .seconds(transition.duration))
                    if self.transition?.id == transition.id { self.transition = nil }
                }
            }
            MapOverlayLayer(snapshot: snapshot, drawing: drawing, hovered: hovered, selected: selected, isolatedFill: isolatedFill)
                .equatable()
        }
        // HDR hues reach the display only from a canvas that keeps values past 1 (each canvas's color mode) and a view
        // allowed the headroom (the inspector window's).
        .onChange(of: snapshot) { old, new in
            // Only a re-scale large enough to see animates, at zoom 1 (the expected size corrected); a batch landing in
            // place swaps, and zooming is the transform's.
            guard old.count > 0, new.count > 0, old.transform == .identity, new.transform == .identity, old.scaleDiffers(from: new) else { return }
            let interval = MapSignposts.signposter.beginInterval("TransitionStart")
            transition = MapTransition(from: old, to: new, duration: reducesMotion ? 0.1 : 0.3)
            MapSignposts.signposter.endInterval("TransitionStart", interval)
        }
    }
}

/// The base layer: every rectangle in one fill per palette entry, the unread region hatched, and the labels that fit.
struct MapBaseLayer: View, Equatable {
    let snapshot: MapSnapshot
    /// The snapshot's view points to the view's now (``MapViewport/drawing(for:)``).
    let drawing: CGAffineTransform
    let usesHDR: Bool

    var body: some View {
        Canvas(opaque: true, colorMode: usesHDR ? .extendedLinear : .nonLinear) { context, size in
            let interval = MapSignposts.signposter.beginInterval("Draw", "\(snapshot.count) rects, \(snapshot.labels.count) labels")
            Self.draw(snapshot, in: &context, size: size, opacity: 1, drawing: drawing, usesHDR: usesHDR)
            MapSignposts.signposter.endInterval("Draw", interval)
        }
        .accessibilityHidden(true)
    }

    static func draw(_ snapshot: MapSnapshot, in context: inout GraphicsContext, size: CGSize, opacity: Double, drawing: CGAffineTransform = .identity, usesHDR: Bool) {
        if opacity == 1 { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(DataPalette.surface)) }
        var layer = context
        layer.opacity = opacity
        // A snapshot made for another transform or size, drawn moved and scaled until the next one lands.
        if drawing != .identity { layer.concatenate(drawing) }
        for fill in MapPalette.drawingOrder where !snapshot.cells[fill].isEmpty {
            drawCells(snapshot.cells[fill], color: MapPalette.color(fill).resolved(usesHDR: usesHDR), in: &layer)
        }
        hatch(snapshot.cells[Int(MapFill.pending)].shapes, in: &layer)
        for label in snapshot.labels {
            drawLabel(label, in: &layer)
        }
    }

    /// One fill's cells: the translucent interiors, then the opaque borders around them.
    static func drawCells(_ cells: MapCells, color: Color, in context: inout GraphicsContext) {
        if !cells.interiors.isEmpty {
            let opacity = MapCells.interiorOpacity(dark: context.environment.colorScheme == .dark)
            context.fill(cells.interiors, with: .color(color.opacity(opacity)))
        }
        context.fill(cells.borders, with: .color(color), style: FillStyle(eoFill: true))
    }

    /// The unread region: fine diagonal lines in the neutral over the surface.
    private static func hatch(_ region: Path, in context: inout GraphicsContext) {
        guard !region.isEmpty else { return }
        var clipped = context
        clipped.clip(to: region)
        let box = region.boundingRect
        var lines = Path()
        var offset = -box.height
        while offset < box.width {
            lines.move(to: CGPoint(x: box.minX + offset, y: box.maxY))
            lines.addLine(to: CGPoint(x: box.minX + offset + box.height, y: box.minY))
            offset += 8
        }
        clipped.stroke(lines, with: .color(DataPalette.neutral.opacity(0.6)), lineWidth: 1)
    }

    private static func drawLabel(_ label: MapLabel, in context: inout GraphicsContext) {
        let font: Font = label.style == .folderHeader || label.style == .folderChip ? .caption.weight(.semibold) : .caption
        let text = context.resolve(Text(verbatim: label.text).font(font).foregroundStyle(.primary))
        let measured = text.measure(in: label.frame.size)
        guard measured.width > 0, measured.height <= label.frame.height else { return }
        let width = min(measured.width, label.frame.width)
        switch label.style {
        case .folderHeader:
            // On the folder's own band: no chip needed.
            context.draw(text, in: CGRect(x: label.frame.minX, y: label.frame.minY + 1, width: width, height: measured.height))
        case .folderChip, .item, .aggregate:
            // A chip of the surface behind the name, so it reads on any fill.
            let chip = CGRect(x: label.frame.minX, y: label.frame.minY, width: width + 8, height: measured.height + 2)
            context.fill(Path(roundedRect: chip, cornerRadius: Radius.small), with: .color(DataPalette.surface.opacity(0.85)))
            context.draw(text, in: chip.insetBy(dx: 4, dy: 1))
        }
    }
}

/// Hover, selection, and an isolated family: redrawn on those changes alone, over an unchanged base layer.
struct MapOverlayLayer: View, Equatable {
    let snapshot: MapSnapshot
    let drawing: CGAffineTransform
    let hovered: Int?
    let selected: [Int]
    let isolatedFill: UInt8?

    var body: some View {
        Canvas { context, _ in
            if drawing != .identity { context.concatenate(drawing) }
            if let isolatedFill {
                // Everything but the isolated family is veiled (folders' bands stay, to keep the structure).
                for fill in 0..<snapshot.cells.count where fill != Int(isolatedFill) && fill != Int(MapFill.folder) {
                    context.fill(snapshot.cells[fill].shapes, with: .color(DataPalette.surface.opacity(0.78)))
                }
            }
            if snapshot.isSearching {
                // What doesn't match is veiled as isolation veils; what matches (or holds a match) is outlined.
                context.fill(snapshot.searchMisses, with: .color(DataPalette.surface.opacity(0.78)))
                context.stroke(snapshot.searchHits, with: .color(.accentColor), lineWidth: 1.5)
            }
            if !selected.isEmpty {
                var outlines = Path()
                var rings = Path()
                for index in selected where index < snapshot.count {
                    let rect = snapshot.rect(index)
                    MapCells.addShape(rect.insetBy(dx: 1, dy: 1), to: &outlines)
                    if rect.width > 6, rect.height > 6 { MapCells.addShape(rect.insetBy(dx: 2.5, dy: 2.5), to: &rings) }
                }
                // The primary ink with a ring of the surface inside it: visible on any fill.
                context.stroke(outlines, with: .color(DataPalette.selectionInk), lineWidth: 2)
                context.stroke(rings, with: .color(DataPalette.surface), lineWidth: 1)
            }
            if let hovered, hovered < snapshot.count {
                var outline = Path()
                MapCells.addShape(snapshot.rect(hovered).insetBy(dx: 0.5, dy: 0.5), to: &outline)
                context.stroke(outline, with: .color(.primary.opacity(0.7)), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Animation between layouts

/// A zoom or re-scale in flight: each node's rectangle moves from its old place to its new one; nodes in only one
/// layout fade.
struct MapTransition: Sendable {
    let id = UUID()
    let from: MapSnapshot
    let to: MapSnapshot
    let start = Date.now
    let duration: Double
    /// For each rectangle of `to`, the index of the same node's rectangle in `from`, or -1.
    let sources: [Int32]

    init(from: MapSnapshot, to: MapSnapshot, duration: Double) {
        self.from = from
        self.to = to
        self.duration = duration
        sources = to.matchingIndices(in: from)
    }
}

struct MapTransitionCanvas: View {
    let transition: MapTransition
    let date: Date
    let reducesMotion: Bool
    let usesHDR: Bool

    var body: some View {
        Canvas(opaque: true, colorMode: usesHDR ? .extendedLinear : .nonLinear) { context, size in
            let interval = MapSignposts.signposter.beginInterval("TransitionFrame")
            defer { MapSignposts.signposter.endInterval("TransitionFrame", interval) }
            let linear = min(1, max(0, date.timeIntervalSince(transition.start) / transition.duration))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(DataPalette.surface))
            if reducesMotion {
                // A crossfade, nothing moving.
                MapBaseLayer.draw(transition.from, in: &context, size: size, opacity: 1 - linear, usesHDR: usesHDR)
                MapBaseLayer.draw(transition.to, in: &context, size: size, opacity: linear, usesHDR: usesHDR)
                return
            }
            // Ease out: fast start, gentle landing.
            let t = 1 - (1 - linear) * (1 - linear)
            let to = transition.to
            var moving = [MapCells](repeating: MapCells(), count: MapFill.count)
            var fading = [MapCells](repeating: MapCells(), count: MapFill.count)
            for index in 0..<to.count {
                let target = to.rect(index)
                let source = Int(transition.sources[index])
                let fill = Int(to.fills[index])
                if source >= 0 {
                    let origin = transition.from.rect(source)
                    moving[fill].add(CGRect(
                        x: origin.minX + (target.minX - origin.minX) * t, y: origin.minY + (target.minY - origin.minY) * t,
                        width: origin.width + (target.width - origin.width) * t, height: origin.height + (target.height - origin.height) * t
                    ))
                } else {
                    fading[fill].add(target)
                }
            }
            var fadingLayer = context
            fadingLayer.opacity = t
            for fill in MapPalette.drawingOrder {
                let color = MapPalette.color(fill).resolved(usesHDR: usesHDR)
                if !moving[fill].isEmpty { MapBaseLayer.drawCells(moving[fill], color: color, in: &context) }
                if !fading[fill].isEmpty { MapBaseLayer.drawCells(fading[fill], color: color, in: &fadingLayer) }
            }
        }
        .accessibilityHidden(true)
    }
}

extension MapSnapshot {
    /// Whether `other` draws at a visibly different scale (a stream's expected size corrected, a resize).
    func scaleDiffers(from other: MapSnapshot) -> Bool {
        guard bounds == other.bounds, scale > 0, other.scale > 0 else { return bounds != other.bounds }
        return abs(scale / other.scale - 1) > 0.02
    }

    /// For each of this snapshot's rectangles, the index of the same node's rectangle in `other`, or -1.
    func matchingIndices(in other: MapSnapshot) -> [Int32] {
        var positions: [Int32: Int32] = [:]
        positions.reserveCapacity(other.count)
        for index in 0..<other.count where other.nodes[index] >= 0 { positions[other.nodes[index]] = Int32(index) }
        return nodes.map { $0 >= 0 ? positions[$0] ?? -1 : -1 }
    }
}

#if DEBUG
/// A made-up tree for previews: folders of every type family and compression, sizes spread over orders of magnitude.
private struct PreviewMapSource: MapSource {
    struct Node {
        var name: String
        var size: Int
        var fill: UInt8
        var children: [Int32] = []
    }

    var nodes: [Node] = [Node(name: "Archive", size: 0, fill: MapFill.folder)]
    var isSearching: Bool { false }

    init(byCompression: Bool) {
        // A fixed linear congruential sequence: the same picture every time.
        var seed: UInt64 = 0x5EED
        func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed >> 33
        }
        for folder in 0..<9 {
            let folderIndex = Int32(nodes.count)
            nodes.append(Node(name: "Folder \(folder)", size: 0, fill: MapFill.folder))
            nodes[0].children.append(folderIndex)
            for item in 0..<(12 + Int(next() % 30)) {
                let family = byCompression ? MapFill.firstCompression + UInt8(next() % 7) : UInt8((folder + Int(next() % 3)) % 8)
                let size = Int(1 << (8 + next() % 14)) + Int(next() % 5_000)
                nodes.append(Node(name: "Item \(item)", size: size, fill: family))
                nodes[Int(folderIndex)].children.append(Int32(nodes.count - 1))
            }
        }
        for index in stride(from: nodes.count - 1, through: 0, by: -1) where !nodes[index].children.isEmpty {
            nodes[index].size = nodes[index].children.reduce(0) { $0 + nodes[Int($1)].size }
            nodes[index].fill = nodes[index].children.map { nodes[Int($0)].fill }.max() ?? 0
        }
    }

    func isFolder(_ node: Int32) -> Bool { !nodes[Int(node)].children.isEmpty }
    func totalSize(_ node: Int32) -> Int { nodes[Int(node)].size }
    func totalCount(_ node: Int32) -> Int { max(1, nodes[Int(node)].children.count) }
    func forEachChild(of node: Int32, _ body: (Int32) -> Void) { nodes[Int(node)].children.forEach(body) }
    func forEachSibling(from first: Int32, through last: Int32, _ body: (Int32) -> Void) {
        // Previews' trees are small: the run is found among its folder's children.
        guard let folder = nodes.firstIndex(where: { $0.children.contains(first) }) else { return }
        let children = nodes[folder].children
        guard let start = children.firstIndex(of: first) else { return }
        let end = children[start...].firstIndex(of: last) ?? children.count - 1
        children[start...end].forEach(body)
    }

    func fill(of node: Int32) -> UInt8 { nodes[Int(node)].fill }
    func name(of node: Int32) -> String { nodes[Int(node)].name }
    func searchMarks(of node: Int32) -> UInt8 { 0 }
}

/// The preview map, zoomed by `zoom` about the point `focus` (a share of the view) when it's above 1.
@MainActor
private func previewMap(byCompression: Bool = false, zoom: Double = 1, focus: CGPoint = CGPoint(x: 0.8, y: 0.12)) -> some View {
    let size = CGSize(width: 720, height: 460)
    let viewport = MapViewport()
    viewport.resize(to: size)
    viewport.transform = MapTransform.identity.zoomed(by: zoom, about: CGPoint(x: size.width * focus.x, y: size.height * focus.y)).clamped(to: size)
    let snapshot = MapLayout.layout(
        PreviewMapSource(byCompression: byCompression), root: 0, world: size, transform: viewport.transform, version: 1, geometry: MapGeometry()
    )
    return MapView(snapshot: snapshot, viewport: viewport, hovered: nil, selected: [], isolatedFill: nil)
        .frame(width: size.width, height: size.height)
}

/// Draws the preview maps to PNG files and quits, when launched with `-RenderMapPreviews DIRECTORY` (Debug builds):
/// a look at the map's drawing where neither screenshots (a locked screen, no permission) nor Xcode's previews work.
@MainActor
enum MapPreviewRenderer {
    static func renderIfAsked() {
        guard let directory = UserDefaults.standard.string(forKey: "RenderMapPreviews") else { return }
        let variants: [(String, Bool, Double, NSAppearance.Name)] = [
            ("types-light", false, 1, .aqua), ("types-dark", false, 1, .darkAqua),
            ("compression-light", true, 1, .aqua), ("compression-dark", true, 1, .darkAqua),
            // The same place at three zooms: nothing moves, small items open where their aggregate was.
            ("zoom-3", false, 3, .aqua), ("zoom-12", false, 12, .aqua), ("zoom-60", false, 60, .aqua),
        ]
        for (name, byCompression, zoom, appearance) in variants {
            // Dynamic colors resolve in the current drawing appearance.
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                let renderer = ImageRenderer(content: previewMap(byCompression: byCompression, zoom: zoom)
                    .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light))
                renderer.scale = 2
                guard let image = renderer.cgImage else { return }
                let url = URL(filePath: directory).appending(path: "\(name).png")
                let rep = NSBitmapImageRep(cgImage: image)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
        }
        exit(0)
    }
}

#Preview("Types, light") { previewMap().preferredColorScheme(.light) }
#Preview("Types, dark") { previewMap().preferredColorScheme(.dark) }
#Preview("Compression, light") { previewMap(byCompression: true).preferredColorScheme(.light) }
#Preview("Compression, dark") { previewMap(byCompression: true).preferredColorScheme(.dark) }
#endif
