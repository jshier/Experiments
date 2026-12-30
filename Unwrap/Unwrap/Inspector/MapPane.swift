import AppKit
import ComposableArchitecture
import os
import SwiftUI

/// The map with its input: hover (a tag naming the item), click to select (⌘ toggles, ⇧ adds the run from the last
/// click), drag to pan (live, with the pointer), ⌥-, ⌘-, or ⇧-drag a marquee, pinch to zoom at the pointer, scroll to
/// zoom or pan (``MapScrolling``: Settings choose which a plain scroll does, and the key that does the other),
/// double-click to zoom to a folder (or a run of small items) or extract a file, a context menu, arrows (←/→ siblings,
/// ↑ the folder, ↓ its first item),
/// Select All, Return and Escape. Its size and transform go to the document, which lays out for them off the main actor.
///
/// Reads the model's snapshot (a new one up to 30 times a second while reading) and the feature's selection; the hover,
/// marquee, and the viewport are this view's own state, and only the map's canvases read the viewport's transform, so
/// a frame of a zoom redraws the map, not this body.
struct MapPane: View {
    @Bindable var store: StoreOf<Inspector>
    let document: InspectorDocument

    @State private var hovered: Int?
    @State private var pointer = CGPoint.zero
    @State private var marquee: CGRect?
    /// The last item clicked or moved to: where a ⇧-click's run and the arrows start.
    @State private var anchor: Int32?
    /// The selected nodes' rectangles in the current snapshot: found when either changes, not on every pointer move.
    @State private var selected: [Int] = []
    /// The pane's size: the world's, at zoom 1.
    @State private var size = CGSize.zero
    @State private var viewport = MapViewport()
    @State private var isHovering = false
    /// The largest items of the last aggregate hovered, for its tag.
    @State private var hoveredRun: (key: AggregateKey, summary: RunSummary)?
    /// The hover tag's size, measured: it's placed to stay inside the map.
    @State private var tagSize = CGSize.zero
    /// Where a pinch started, which it zooms about.
    @State private var pinchCenter: CGPoint?
    /// What the button held down is doing: nothing yet (a click, so far), or what its first move decided.
    @State private var drag: DragMode?
    /// The last click's time and place, for telling a double-click (``NSEvent/doubleClickInterval``, a few points).
    @State private var lastClick: (time: ContinuousClock.Instant, location: CGPoint)?
    /// The pan probe's: when the pan in progress took its first step, and how long the last one followed the pointer.
    @State private var panStart: ContinuousClock.Instant?
    @State private var panFollowed: Duration?
    /// Waits for scrolling to pause, then settles the transform (a layout for it exactly, and the focus folder).
    @State private var settling: Task<Void, Never>?
    /// A zoom to fit in flight.
    @State private var fitting: Task<Void, Never>?
    /// The selection's count and size, for the context menu's extract command.
    @State private var selectionTotals: (selection: Set<Int32>, totals: SelectionTotals)?
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private enum DragMode: Equatable {
        /// Down and not yet moved past ``clickSlop``: a click if it comes up here.
        case pressed
        case marquee
        /// The translation applied so far.
        case pan(CGSize)
    }

    /// How far the pointer may move with the button down and still click (AppKit's drag threshold is about this).
    private static let clickSlop: CGFloat = 4

    var body: some View {
        if Self.panProbe {
            // The probe's element beside the map, not in it or on it: a container (the map) publishes no value, and
            // a background or overlay of the map takes its identifier.
            ZStack(alignment: .topLeading) {
                map
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier(AccessibilityID.Inspector.panProbe)
                    .accessibilityLabel(Text(verbatim: panFollowed.map { "\($0 / .seconds(1))" } ?? "none"))
                OriginProbe(viewport: viewport)
            }
        } else {
            map
        }
    }

    @ViewBuilder
    private var map: some View {
        let snapshot = document.model.snapshot
        MapView(snapshot: snapshot, viewport: viewport, hovered: hovered, selected: selected, isolatedFill: store.isolatedFill)
            .overlay(alignment: .topLeading) {
                if let marquee {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.12))
                        .strokeBorder(Color.accentColor, lineWidth: 1)
                        .frame(width: marquee.width, height: marquee.height)
                        .offset(x: marquee.minX, y: marquee.minY)
                        .allowsHitTesting(false)
                } else if let hovered, hovered < snapshot.count {
                    let origin = tagOrigin()
                    HoverTag(snapshot: snapshot, index: hovered, run: hoveredRun.flatMap { $0.key == aggregateKey(at: hovered, in: snapshot) ? $0.summary : nil })
                        .fixedSize()
                        .onGeometryChange(for: CGSize.self, of: \.size) { tagSize = $0 }
                        .offset(x: origin.x, y: origin.y)
                        .allowsHitTesting(false)
                }
            }
            .clipped()
            .contentShape(.rect)
            .onGeometryChange(for: CGSize.self, of: \.size) { newSize in
                size = newSize
                viewport.resize(to: newSize)
                document.setSize(newSize)
                document.setTransform(viewport.transform, settled: true)
            }
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case let .active(location):
                    pointer = location
                    isHovering = true
                    let hit = snapshot.hit(toSnapshot(location, snapshot))
                    if hit != hovered { hovered = hit }
                case .ended:
                    isHovering = false
                    hovered = nil
                }
            }
            .onChange(of: snapshot) { old, new in
                keepPlace(from: old, to: new)
                // Indices are per snapshot: what's under a still pointer is found again in the new one.
                rehover(in: new)
            }
            .task(id: store.phase == .read) {
                guard Self.zoomProbe, store.phase == .read else { return }
                await probeZoom()
            }
            .onChange(of: store.fitGeneration) {
                let zoom = store.zoom
                Task {
                    guard let rect = await document.worldRect(of: zoom), store.zoom == zoom else { return }
                    fit(rect)
                }
            }
            .task(id: hovered.flatMap { aggregateKey(at: $0, in: snapshot) }) {
                // The names of the aggregate's largest items (the layout kept their ids), from the tree off the main
                // actor; moving on cancels. Its key changes only when a larger member arrives, not with every layout.
                guard let hovered, let key = aggregateKey(at: hovered, in: snapshot), hoveredRun?.key != key else { return }
                let summary = await document.summary(of: snapshot.aggregates[Int(-1 - snapshot.nodes[hovered])])
                guard !Task.isCancelled else { return }
                hoveredRun = (key, summary)
            }
            .task(id: store.selection) {
                let selection = store.selection
                guard !selection.isEmpty else { return }
                let totals = await document.totals(of: selection)
                guard !Task.isCancelled else { return }
                selectionTotals = (selection, totals)
            }
            .onChange(of: SelectionKey(version: snapshot.version, selection: store.selection), initial: true) { _, key in
                selected = key.selection.isEmpty ? [] : snapshot.nodes.indices.filter { key.selection.contains(snapshot.nodes[$0]) }
            }
            .background {
                PointerEventReader(
                    onScroll: { event, location in scrolled(event, at: location) },
                    onMagnify: { event, location in magnified(event, at: location) }
                )
            }
            .gesture(pointerGesture(snapshot))
            .pointerStyle(isPanning ? .grabActive : nil)
            .contextMenu {
                contextMenu(snapshot)
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(.return) {
                guard store.selection.count == 1, let node = store.selection.first, let index = snapshot.index(of: node) else { return .ignored }
                store.send(.itemDoubleClicked(node, isFolder: snapshot.folders[index]))
                return .handled
            }
            .onKeyPress(.space) {
                guard !store.selection.isEmpty else { return .ignored }
                store.send(.spaceKeyPressed)
                return .handled
            }
            .onKeyPress(.escape) {
                guard !store.selection.isEmpty else { return .ignored }
                store.send(.escapeKeyPressed)
                return .handled
            }
            .onMoveCommand { direction in
                move(direction, in: snapshot)
            }
            .onCommand(#selector(NSResponder.selectAll(_:))) {
                store.send(.selectAllChosen(folder: store.zoom ?? snapshot.root))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(.mapAccessibilityLabel(archive: store.name)))
            .accessibilityIdentifier(AccessibilityID.Inspector.map)
            .accessibilityChildren {
                MapAccessibilityItems(snapshot: snapshot, selection: store.selection) { node, isFolder in
                    store.send(.itemDoubleClicked(node, isFolder: isFolder))
                }
                .equatable()
            }
    }

    private struct SelectionKey: Equatable {
        var version: Int
        var selection: Set<Int32>
    }

    /// What an aggregate's tag lists: its largest members (how many others there are comes from the snapshot shown).
    private struct AggregateKey: Hashable {
        var largest: [Int32]
    }

    /// The key of the aggregate at `index` (`nil` for anything else).
    private func aggregateKey(at index: Int, in snapshot: MapSnapshot) -> AggregateKey? {
        guard index < snapshot.count, snapshot.nodes[index] < 0, snapshot.nodes[index] != Int32.min else { return nil }
        return AggregateKey(largest: snapshot.aggregates[Int(-1 - snapshot.nodes[index])].largestNodes)
    }

    /// `point` (in the view) in the snapshot's coordinates: it was made for another transform, or another size.
    private func toSnapshot(_ point: CGPoint, _ snapshot: MapSnapshot) -> CGPoint {
        point.applying(viewport.drawing(for: snapshot).inverted())
    }

    private func toSnapshot(_ rect: CGRect, _ snapshot: MapSnapshot) -> CGRect {
        rect.applying(viewport.drawing(for: snapshot).inverted())
    }

    /// The snapshot's rectangle `index` where it's drawn now.
    private func inView(_ index: Int, _ snapshot: MapSnapshot) -> CGRect {
        snapshot.rect(index).applying(viewport.drawing(for: snapshot))
    }

    /// What's under a still pointer, found again (a new snapshot, or the map moved under it).
    private func rehover(in snapshot: MapSnapshot) {
        let hit = isHovering ? snapshot.hit(toSnapshot(pointer, snapshot)) : nil
        if hit != hovered { hovered = hit }
    }

    // MARK: Pointer

    /// Where the hover tag goes: below and after the pointer, or before it or above it where it would leave the map,
    /// and never past the map's edges.
    private func tagOrigin() -> CGPoint {
        let margin: CGFloat = 4
        var x = pointer.x + 14
        var y = pointer.y + 16
        if x + tagSize.width > size.width - margin { x = pointer.x - 8 - tagSize.width }
        if y + tagSize.height > size.height - margin { y = pointer.y - 8 - tagSize.height }
        x = max(margin, min(x, size.width - margin - tagSize.width))
        y = max(margin, min(y, size.height - margin - tagSize.height))
        return CGPoint(x: x, y: y)
    }

    // MARK: Zooming and panning

    /// For measuring zooms (launched with `-MapZoomProbe YES`, with `-FrameProbe YES` and the map's signposts): once
    /// the archive is read, a scroll's worth of zoom steps into the view's centre, 8 ms apart, to about 190×, and back
    /// out, each settling as a scroll does.
    private static let zoomProbe = UserDefaults.standard.bool(forKey: "MapZoomProbe")

    private func probeZoom() async {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        try? await Task.sleep(for: .milliseconds(500))
        for factor in [1.06, 1 / 1.06] {
            let interval = MapSignposts.signposter.beginInterval("ZoomProbe", "\(factor > 1 ? "in" : "out")")
            for _ in 0..<90 {
                guard !Task.isCancelled else { return }
                zoom(by: factor, about: center)
                try? await Task.sleep(for: .milliseconds(8))
            }
            settle(findingFocus: true)
            MapSignposts.signposter.endInterval("ZoomProbe", interval)
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    /// For checking pans follow the pointer (launched with `-MapPanProbe YES`, as the UI tests' inspector suite is):
    /// the map's accessibility value is how long the last pan followed the pointer, its first step to the button
    /// coming up, in seconds. A drag SwiftUI holds back until mouse-up (as a `MagnifyGesture` beside it did) takes all
    /// its steps at the end, and reads 0.
    private static let panProbe = UserDefaults.standard.bool(forKey: "MapPanProbe")

    /// Scrolling over the map zooms at the pointer or moves the map, as Settings say (``MapScrolling``, read per event so
    /// a change applies to the next scroll). Whether the event was the map's: the reader passes only those over the map.
    private func scrolled(_ event: NSEvent, at location: CGPoint) -> Bool {
        let scrolling = MapScrolling(defaults: .standard)
        let effect = scrolling.effect(
            deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY),
            isPrecise: event.hasPreciseScrollingDeltas, holding: event.modifierFlags
        )
        switch effect {
        case nil:
            return false
        case let .zoom(factor):
            if factor != 1 { zoom(by: factor, about: location) }
        case let .pan(offset):
            pan(by: offset)
        }
        return true
    }

    /// Moves the map by `offset` points (a scroll's), settling once scrolling pauses, as a zoom does.
    private func pan(by offset: CGSize) {
        guard size.width > 0, size.height > 0, offset != .zero else { return }
        fitting?.cancel()
        move(to: viewport.transform.panned(by: offset).clamped(to: size))
        settleSoon()
    }

    /// A pinch zooms continuously at where it started. AppKit's magnify events, not `MagnifyGesture`: beside the
    /// pointer's drag, that gesture holds every step of the drag back until the button comes up (measured 2026-12-20:
    /// 195 steps in one burst at mouse-up with it, each drawn as it came without).
    private func magnified(_ event: NSEvent, at location: CGPoint) -> Bool {
        switch event.phase {
        case .began:
            pinchCenter = location
        case .ended, .cancelled:
            pinchCenter = nil
            settle(findingFocus: true)
            return true
        default:
            break
        }
        zoom(by: 1 + Double(event.magnification), about: pinchCenter ?? location)
        return true
    }

    private func zoom(by factor: Double, about location: CGPoint) {
        guard size.width > 0, size.height > 0 else { return }
        fitting?.cancel()
        move(to: viewport.transform.zoomed(by: factor, about: location).clamped(to: size))
        settleSoon()
    }

    /// The map seen from `transform`, laid out for it when the last snapshot would show too little.
    private func move(to transform: MapTransform, settled: Bool = false) {
        guard transform != viewport.transform || settled else { return }
        viewport.transform = transform
        document.setTransform(transform, settled: settled)
        rehover(in: document.model.snapshot)
    }

    /// Settles once scrolling has paused: a gesture has no end event for a wheel.
    private func settleSoon() {
        settling?.cancel()
        settling = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            settle(findingFocus: true)
        }
    }

    /// A layout for the transform exactly; whether it's zoomed in; and, after the person's own zoom or pan (not a
    /// zoom to fit, which set the focus itself), the folder it settled on.
    private func settle(findingFocus: Bool) {
        settling?.cancel()
        move(to: viewport.transform, settled: true)
        let isMagnified = viewport.transform.scale > 1.001
        if store.isMapMagnified != isMagnified { $store.isMapMagnified.wrappedValue = isMagnified }
        guard findingFocus else { return }
        let focus = focusFolder()
        if focus != store.zoom { store.send(.focusChanged(focus)) }
    }

    /// The deepest folder drawn with its insides at the view's centre that spans nearly all of the view one way: what
    /// the breadcrumb and legend follow. `nil` (where the map opens) when the map is barely zoomed in.
    private func focusFolder() -> Int32? {
        guard viewport.transform.scale > 1.05 else { return nil }
        let snapshot = document.model.snapshot
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var focus: Int32?
        // Folders come before what's inside them: the last that qualifies is the deepest.
        for index in 0..<snapshot.count where snapshot.nodes[index] >= 0 && snapshot.fills[index] == MapFill.folder && snapshot.folders[index] {
            let rect = inView(index, snapshot)
            if rect.contains(center), rect.width >= size.width * 0.9 || rect.height >= size.height * 0.9 { focus = snapshot.nodes[index] }
        }
        return focus
    }

    /// Animates to show `rect` (world) whole: the scale's logarithm moves evenly, with the point that stays put fixed,
    /// so a deep zoom doesn't leap.
    private func fit(_ rect: CGRect) {
        guard size.width > 0, size.height > 0 else { return }
        animate(to: MapTransform.fitting(rect, in: size))
    }

    private func animate(to target: MapTransform) {
        fitting?.cancel()
        settling?.cancel()
        let start = viewport.transform
        let duration = reducesMotion ? 0 : 0.35
        let size = size
        fitting = Task {
            let clock = ContinuousClock()
            let began = clock.now
            while !Task.isCancelled {
                let elapsed = (clock.now - began) / .seconds(1)
                let progress = duration > 0 ? min(1, elapsed / duration) : 1
                let eased = 1 - pow(1 - progress, 3)
                guard progress < 1 else { break }
                move(to: Self.interpolate(start, target, eased, size: size))
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard !Task.isCancelled else { return }
            move(to: target)
            settle(findingFocus: false)
        }
    }

    /// The transform `t` of the way from `a` to `b`: the scale geometric, the view's centre moving so the point the
    /// zoom is about stays where it is.
    private static func interpolate(_ a: MapTransform, _ b: MapTransform, _ t: Double, size: CGSize) -> MapTransform {
        let scale = exp(log(a.scale) + (log(b.scale) - log(a.scale)) * t)
        let centerA = CGPoint(x: a.origin.x + size.width / 2 / a.scale, y: a.origin.y + size.height / 2 / a.scale)
        let centerB = CGPoint(x: b.origin.x + size.width / 2 / b.scale, y: b.origin.y + size.height / 2 / b.scale)
        // How far along the centre is: by the inverse scale, which a fixed point moves with; evenly when the scale stays.
        let w = abs(b.scale / a.scale - 1) < 1e-6 ? t : (1 / scale - 1 / a.scale) / (1 / b.scale - 1 / a.scale)
        let center = CGPoint(x: centerA.x + (centerB.x - centerA.x) * w, y: centerA.y + (centerB.y - centerA.y) * w)
        return MapTransform(scale: scale, origin: CGPoint(x: center.x - size.width / 2 / scale, y: center.y - size.height / 2 / scale)).clamped(to: size)
    }

    /// Pans (or zooms, for one larger than the view) to show the snapshot's rectangle `index`, if it isn't in view.
    private func reveal(_ index: Int, in snapshot: MapSnapshot) {
        let rect = inView(index, snapshot)
        let view = CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8)
        guard !view.contains(rect) else { return }
        let world = snapshot.transform.toWorld(snapshot.rect(index))
        guard rect.width <= view.width, rect.height <= view.height else { return fit(world) }
        let dx = rect.minX < view.minX ? view.minX - rect.minX : rect.maxX > view.maxX ? view.maxX - rect.maxX : 0
        let dy = rect.minY < view.minY ? view.minY - rect.minY : rect.maxY > view.maxY ? view.maxY - rect.maxY : 0
        animate(to: viewport.transform.panned(by: CGSize(width: dx, height: dy)).clamped(to: size))
    }

    /// When a snapshot whose places moved lands (entries arrived, the view was resized) while zoomed in, the item at
    /// the view's centre keeps its place and size on screen: the transform follows it.
    private func keepPlace(from old: MapSnapshot, to new: MapSnapshot) {
        guard old.count > 0, new.geometryVersion != old.geometryVersion, viewport.transform.scale > 1.001,
              let index = old.hit(toSnapshot(CGPoint(x: size.width / 2, y: size.height / 2), old)) else { return }
        let node = old.nodes[index]
        guard node >= 0, let newIndex = new.index(of: node) else { return }
        let before = inView(index, old), after = inView(newIndex, new)
        guard before.width > 0, before.height > 0, after.width > 0, after.height > 0 else { return }
        let ratio = ((before.width * before.height) / (after.width * after.height)).squareRoot()
        let transform = viewport.transform
        let origin = CGPoint(
            x: transform.origin.x + (after.midX * ratio - before.midX) / (transform.scale * ratio),
            y: transform.origin.y + (after.midY * ratio - before.midY) / (transform.scale * ratio)
        )
        move(to: MapTransform(scale: transform.scale * ratio, origin: origin).clamped(to: size), settled: true)
    }

    /// The keys held that change what a click or a drag selects.
    private static var clickModifiers: Inspector.ClickModifiers {
        let flags = NSEvent.modifierFlags
        var modifiers: Inspector.ClickModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    private func click(at location: CGPoint, in snapshot: MapSnapshot) {
        isFocused = true
        let modifiers = Self.clickModifiers
        guard let index = snapshot.hit(toSnapshot(location, snapshot)) else {
            store.send(.mapBackgroundClicked(modifiers))
            return
        }
        let node = snapshot.nodes[index]
        if node == Int32.min { return }
        if node < 0 {
            // An aggregate: its items, too small to draw here, are selected (a double-click zooms to them).
            let aggregate = snapshot.aggregates[Int(-1 - node)]
            store.send(.smallItemsClicked(SiblingRun(folder: aggregate.parent, first: aggregate.first, last: aggregate.last)))
            anchor = nil
            return
        }
        if modifiers.contains(.shift), let anchor, let from = snapshot.index(of: anchor), snapshot.parents[from] == snapshot.parents[index] {
            // The run between the two, including items merged too small to draw: the document knows them.
            store.send(.shiftClicked(SiblingRun(folder: snapshot.parents[index], first: anchor, last: node)))
            return
        }
        store.send(.itemClicked(node, modifiers))
        anchor = node
    }

    // MARK: Keys

    /// ←/→ the previous or next item in the folder, ↑ the folder, ↓ its first item; from the last item clicked, or the
    /// focus folder's first item in view. The map pans to show where it went.
    private func move(_ direction: MoveCommandDirection, in snapshot: MapSnapshot) {
        let current = (anchor ?? (store.selection.count == 1 ? store.selection.first : nil)).flatMap { snapshot.index(of: $0) }
        guard let current else {
            let folder = store.zoom ?? snapshot.root
            let view = CGRect(origin: .zero, size: size)
            if let first = snapshot.nodes.indices.first(where: {
                snapshot.nodes[$0] >= 0 && snapshot.parents[$0] == folder && inView($0, snapshot).intersects(view)
            }) {
                select(snapshot.nodes[first])
            }
            return
        }
        let target: Int? = switch direction {
        case .left: snapshot.sibling(of: current, step: -1)
        case .right: snapshot.sibling(of: current, step: 1)
        case .up: snapshot.parents[current] == snapshot.root ? nil : snapshot.index(of: snapshot.parents[current])
        case .down: snapshot.firstChild(of: current)
        @unknown default: nil
        }
        guard let target else { return }
        select(snapshot.nodes[target])
        reveal(target, in: snapshot)
    }

    private func select(_ node: Int32) {
        store.send(.arrowKeyPressed(selecting: node))
        anchor = node
    }

    /// A press that came up where it went down: a click, or the second of a double-click (which clicked first, as
    /// AppKit's do).
    private func pressEnded(at location: CGPoint, in snapshot: MapSnapshot) {
        let now = ContinuousClock.now
        if let lastClick, now - lastClick.time <= .seconds(NSEvent.doubleClickInterval),
           hypot(location.x - lastClick.location.x, location.y - lastClick.location.y) <= Self.clickSlop {
            self.lastClick = nil
            return doubleClick(at: location, in: snapshot)
        }
        lastClick = (now, location)
        click(at: location, in: snapshot)
    }

    private func doubleClick(at location: CGPoint, in snapshot: MapSnapshot) {
        guard let index = snapshot.hit(toSnapshot(location, snapshot)) else { return }
        let node = snapshot.nodes[index]
        if node < 0, node != Int32.min {
            // A run of small items: zoomed to, where they open.
            fit(snapshot.transform.toWorld(snapshot.rect(index)))
            return
        }
        guard node >= 0 else { return }
        store.send(.itemDoubleClicked(node, isFolder: snapshot.folders[index]))
    }

    private var isPanning: Bool {
        if case .pan = drag { true } else { false }
    }

    /// Every press of the button, as one gesture: up where it went down is a click (a second within the double-click
    /// interval, a double-click); moved, it pans the map with the pointer, or with ⌥, ⌘, or ⇧ held as it starts moving,
    /// draws a marquee (⌘ and ⇧ adding to the selection). One gesture, because SwiftUI holds a drag back behind tap
    /// gestures beside it, and a pan has to follow the pointer from its first move.
    private func pointerGesture(_ snapshot: MapSnapshot) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                if drag == nil { drag = .pressed }
                if drag == .pressed {
                    guard hypot(value.translation.width, value.translation.height) > Self.clickSlop else { return }
                    drag = NSEvent.modifierFlags.isDisjoint(with: [.option, .command, .shift]) ? .pan(.zero) : .marquee
                    lastClick = nil
                    if Self.panProbe { panStart = .now }
                }
                if case let .pan(applied) = drag {
                    fitting?.cancel()
                    let step = CGSize(width: value.translation.width - applied.width, height: value.translation.height - applied.height)
                    move(to: viewport.transform.panned(by: step).clamped(to: size))
                    drag = .pan(value.translation)
                    return
                }
                marquee = CGRect(
                    x: min(value.startLocation.x, value.location.x), y: min(value.startLocation.y, value.location.y),
                    width: abs(value.location.x - value.startLocation.x), height: abs(value.location.y - value.startLocation.y)
                )
            }
            .onEnded { value in
                defer { drag = nil }
                if drag == .pressed || drag == nil { return pressEnded(at: value.startLocation, in: snapshot) }
                if case .pan = drag {
                    if let panStart { panFollowed = .now - panStart }
                    panStart = nil
                    return settle(findingFocus: true)
                }
                guard let area = marquee else { return }
                marquee = nil
                // Items it touches: files and folders too small to show insides (a folder drawn with its insides is
                // represented by what's inside it); aggregates and the unread region aren't items.
                let nodes = snapshot.hits(in: toSnapshot(area, snapshot)).compactMap { index -> Int32? in
                    let node = snapshot.nodes[index]
                    guard node >= 0, snapshot.fills[index] != MapFill.folder else { return nil }
                    return node
                }
                store.send(.marqueeDragged(nodes, Self.clickModifiers))
            }
    }

    // MARK: Menu

    /// "Extract 3 Items (1.2 GB)": how many and what they hold, once the document has added them up (a moment after
    /// the selection changes).
    private var extractSelectionTitle: LocalizedStringResource {
        guard let selectionTotals, selectionTotals.selection == store.selection else {
            return .mapExtractSelected
        }
        let totals = selectionTotals.totals
        let size = Int64(totals.bytes).formatted(.byteCount(style: .file))
        return .mapExtractItemsSize(count: totals.items, size: size)
    }

    @ViewBuilder
    private func contextMenu(_ snapshot: MapSnapshot) -> some View {
        if let hovered, hovered < snapshot.count, snapshot.nodes[hovered] >= 0 {
            let node = snapshot.nodes[hovered]
            let isFolder = snapshot.folders[hovered]
            Button(.mapExtractNamed(name: snapshot.names[hovered])) {
                store.send(.extractItemsTapped([node]))
            }
            .disabled(!store.canExtract)
            if isFolder {
                Button(.mapZoomIn) {
                    store.send(.zoomInTapped(node))
                }
            } else {
                Button(.quickLook) {
                    store.send(.quickLookTapped([node]))
                }
                .disabled(!store.canExtract)
            }
            let folder = snapshot.parents[hovered]
            Button(.mapShowInOutline) {
                store.send(.showInOutlineTapped(node, folder: folder))
                anchor = node
            }
        }
        if !store.selection.isEmpty {
            Button(extractSelectionTitle) {
                store.send(.extractButtonTapped)
            }
            .disabled(!store.canExtract)
        }
    }
}

/// The pan probe's second element: the map's origin (its transform's, world points at the view's top leading corner),
/// "x,y". A view of its own, so only it reads the viewport's transform and redraws as the map moves.
private struct OriginProbe: View {
    let viewport: MapViewport

    var body: some View {
        let origin = viewport.transform.origin
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier(AccessibilityID.Inspector.originProbe)
            .accessibilityLabel(Text(verbatim: "\(origin.x),\(origin.y)"))
    }
}

/// Scroll-wheel and pinch (magnify) events over the map: SwiftUI gives scrolls only to scroll views, and its
/// `MagnifyGesture` holds a drag beside it back until mouse-up. An event monitor of this view's own while it's in a
/// window, taking the events of its window whose pointer is inside it (by its bounds, not SwiftUI's hover, which a
/// pointer that arrives without moving, or a synthesized scroll, never starts). It takes no clicks: it's behind the
/// map and hit-tests to nothing.
private struct PointerEventReader: NSViewRepresentable {
    /// The event and where it is, in the map's coordinates; whether it was taken.
    let onScroll: (NSEvent, CGPoint) -> Bool
    let onMagnify: (NSEvent, CGPoint) -> Bool

    func makeNSView(context: Context) -> ReaderView {
        ReaderView()
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.onScroll = onScroll
        view.onMagnify = onMagnify
    }

    final class ReaderView: NSView {
        var onScroll: ((NSEvent, CGPoint) -> Bool)?
        var onMagnify: ((NSEvent, CGPoint) -> Bool)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            // unsafe: AppKit keeps a view's window set while the view is in it; read here, during the move.
            guard unsafe window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                // Local monitors are called on the main thread, with the event being dispatched.
                let taken = MainActor.assumeIsolated {
                    // unsafe: both windows are read during the event's dispatch, while AppKit holds them.
                    guard let self, unsafe event.window === self.window,
                          let handler = event.type == .magnify ? self.onMagnify : self.onScroll else { return false }
                    let point = self.convert(event.locationInWindow, from: nil)
                    return self.bounds.contains(point) && handler(event, point)
                }
                return taken ? nil : event
            }
        }
    }
}

/// The hover tag: name, size, and share of what's under the pointer; over an aggregate, its largest items once the
/// document has found them.
private struct HoverTag: View {
    let snapshot: MapSnapshot
    let index: Int
    let run: RunSummary?

    var body: some View {
        let node = snapshot.nodes[index]
        let bytes = snapshot.bytes[index]
        let share = Double(bytes) / Double(max(1, snapshot.rootBytes))
        VStack(alignment: .leading, spacing: Spacing.text) {
            Group {
                if node == Int32.min {
                    Text(.mapNotReadYet)
                } else if node < 0 {
                    Text(.mapSmallerItems(count: snapshot.aggregates[Int(-1 - node)].count))
                } else {
                    Text(verbatim: snapshot.names[index])
                }
            }
            .textRole(.body)
            .lineLimit(1)
            Text(.mapHoverSizeShare(size: Int64(bytes).formatted(.byteCount(style: .file)), share: share.formatted(.percent.precision(.fractionLength(1)))))
                .textRole(.numeric)
            if let run, !run.items.isEmpty {
                Divider()
                Grid(alignment: .leading, horizontalSpacing: Spacing.compact, verticalSpacing: Spacing.text) {
                    ForEach(Array(run.items.enumerated()), id: \.offset) { _, item in
                        GridRow {
                            Image(systemName: item.isFolder ? "folder" : "doc")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(verbatim: item.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(Int64(item.bytes), format: .byteCount(style: .file))
                                .textRole(.numeric)
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .textRole(.secondary)
                // From the snapshot shown: a run still growing has more than when its names were fetched.
                let others = snapshot.aggregates[Int(-1 - node)].members - run.items.count
                if others > 0 {
                    Text(.mapHoverMore(count: others))
                        .textRole(.secondary)
                }
            }
        }
        .padding(.horizontal, Spacing.compact)
        .padding(.vertical, Spacing.text)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.small))
        .frame(maxWidth: 320, alignment: .leading)
    }
}

/// VoiceOver's view of the map: the largest items shown (at most 30), each with its size, share, selection, and an
/// action; the list pane is the full form.
private struct MapAccessibilityItems: View, Equatable {
    let snapshot: MapSnapshot
    let selection: Set<Int32>
    let open: (Int32, Bool) -> Void

    /// The same snapshot and selection are the same items (the closure only sends to the store, which doesn't change):
    /// a pointer move re-evaluates the pane, not this sort of every rectangle.
    static func ==(lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot.version == rhs.snapshot.version && lhs.selection == rhs.selection
    }

    var body: some View {
        let view = CGRect(origin: .zero, size: snapshot.viewSize)
        let items = snapshot.nodes.indices
            .filter { snapshot.nodes[$0] >= 0 && snapshot.nodes[$0] != snapshot.root && snapshot.rect($0).intersects(view) }
            .sorted { snapshot.bytes[$0] > snapshot.bytes[$1] }
            .prefix(30)
        ZStack(alignment: .topLeading) {
            ForEach(Array(items), id: \.self) { index in
                let rect = snapshot.rect(index)
                let node = snapshot.nodes[index]
                Rectangle()
                    .fill(.clear)
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .accessibilityLabel(Text(verbatim: snapshot.names[index]))
                    .accessibilityValue(Text(.mapItemAccessibilityValue(
                        size: Int64(snapshot.bytes[index]).formatted(.byteCount(style: .file)),
                        share: (Double(snapshot.bytes[index]) / Double(max(1, snapshot.rootBytes))).formatted(.percent.precision(.fractionLength(0)))
                    )))
                    .accessibilityAddTraits(selection.contains(node) ? .isSelected : [])
                    .accessibilityAction(named: snapshot.folders[index]
                        ? Text(.mapZoomIn)
                        : Text(.extract)) {
                            open(node, snapshot.folders[index])
                    }
            }
        }
    }
}
