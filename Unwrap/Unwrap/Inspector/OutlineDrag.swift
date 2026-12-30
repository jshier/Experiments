import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Rows of the outline dragged to the Finder, as promises: nothing is extracted before they're dropped, and then by the
// app (``Archiver``), into the folder the Finder names. AppKit's file promises, because nothing in SwiftUI's
// (`dragContainer`, `FileRepresentation`) says that the Finder takes several from it, or folders.

public extension OutlineRow {
    /// What a drag that starts on `pressed` carries: the selected rows if it's one of them, else that row; without those
    /// inside a folder that's carried too.
    static func dragged(from pressed: OutlineRow, in rows: [OutlineRow], selection: Set<Int32>) -> [OutlineRow] {
        guard pressed.id >= 0 else { return [] }
        guard selection.contains(pressed.id) else { return [pressed] }
        var dragged: [OutlineRow] = []
        // The depth of the last carried folder, while the rows under it go by.
        var folderDepth: Int?
        for row in rows {
            if let depth = folderDepth {
                if row.depth > depth { continue }
                folderDepth = nil
            }
            guard row.id >= 0, selection.contains(row.id) else { continue }
            dragged.append(row)
            if row.isFolder { folderDepth = row.depth }
        }
        return dragged
    }

    /// Its name as a file's: a path's last component (a name can hold more than one, when the archive is deep).
    var fileName: String {
        let name = name.split(separator: "/").last.map(String.init) ?? ""
        return ["", ".", ".."].contains(name) ? "Item" : name
    }

    /// What the Finder is promised.
    var promisedType: UTType {
        guard !isFolder else { return .folder }
        let type = UTType(filenameExtension: (fileName as NSString).pathExtension) ?? .data
        // A file promise is one of data (or a folder): not a package's type, which a file may have the extension of.
        return type.conforms(to: .data) ? type : .data
    }
}

/// One dragged row, for the Finder: names it, and passes its promise on when it's dropped.
final class PromisedItem: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private let drag: UUID
    private let inspector: UUID
    private let name: String
    private let node: Int32
    private let nodes: [Int32]
    private let promised: @MainActor @Sendable (ItemPromise) -> Void

    init(
        _ row: OutlineRow, of nodes: [Int32], drag: UUID, inspector: UUID, promised: @escaping @MainActor @Sendable (ItemPromise) -> Void
    ) {
        self.drag = drag
        self.inspector = inspector
        name = row.fileName
        node = row.id
        self.nodes = nodes
        self.promised = promised
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    /// Off the main thread, and never held up: the answer comes when the item is there.
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    // (With the completion handler: the compiler crashes on the `async` form, Swift 6.4.4.)
    nonisolated func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (any Error?) -> Void
    ) {
        // unsafe: AppKit's block, which may be called on any thread, and is once: by the reply.
        nonisolated(unsafe) let completion = completionHandler
        let reply = PromiseReply { failure in unsafe completion(failure?.cocoaError) }
        let promise = ItemPromise(drag: drag, inspector: inspector, nodes: nodes, node: node, destination: url, reply: reply)
        Task { @MainActor [promised] in promised(promise) }
    }
}

/// Where the outline's rows are, for the drag's own mouse tracking: each keeps a view of its own in here while it's shown.
@MainActor
final class OutlineRowAnchors {
    private let views = NSHashTable<OutlineRowAnchor.AnchorView>.weakObjects()

    func insert(_ view: OutlineRowAnchor.AnchorView) { views.add(view) }

    /// The node of the row at the height of `point` (in `window`'s coordinates), and how far `point` is from its leading
    /// edge.
    func row(at point: CGPoint, in window: NSWindow) -> (node: Int32, distance: CGFloat)? {
        for view in views.allObjects {
            // unsafe: AppKit keeps a view's window set while the view is in it; compared at once.
            guard unsafe view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
            let frame = view.convert(view.bounds, to: nil)
            guard frame.minY <= point.y, point.y < frame.maxY else { continue }
            return (view.node, view.userInterfaceLayoutDirection == .rightToLeft ? frame.maxX - point.x : point.x - frame.minX)
        }
        return nil
    }
}

/// Behind a row, marking where it is.
struct OutlineRowAnchor: NSViewRepresentable {
    let node: Int32
    let anchors: OutlineRowAnchors

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        anchors.insert(view)
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.node = node
    }

    final class AnchorView: NSView {
        var node: Int32 = -1

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The outline's dragging source, behind the list.
///
/// The list keeps its clicks: a press on a row is watched from its mouse-down until the button comes up, when the list is
/// given both events, or the pointer moves far enough for a drag, when it gets neither.
struct OutlineDragReader: NSViewRepresentable {
    let anchors: OutlineRowAnchors
    let canDrag: Bool
    let inspector: UUID
    let rows: [OutlineRow]
    let selection: Set<Int32>
    /// A row outside the selection was pressed: it's selected at once, as the list would.
    let select: (Int32) -> Void
    let promised: @MainActor @Sendable (ItemPromise) -> Void

    func makeNSView(context: Context) -> SourceView { SourceView() }

    func updateNSView(_ view: SourceView, context: Context) {
        view.reader = self
    }

    final class SourceView: NSView, NSDraggingSource {
        var reader: OutlineDragReader?
        private var monitor: Any?
        /// How far the pointer moves with the button down before it's a drag, AppKit's own distance.
        private static let threshold: CGFloat = 4
        private static let chevronWidth = OutlineRowView.chevronWidth + Spacing.text
        private static let indentation = OutlineRowView.indentation
        /// The most rows drawn under the pointer: the count beside it says how many there are.
        private static let maximumDrawnRows = 8

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            // unsafe: AppKit keeps a view's window set while the view is in it; read here, during the move.
            guard unsafe window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                // Local monitors are called on the main thread, with the event being dispatched.
                let isDrag = MainActor.assumeIsolated { self?.pressed(event) ?? false }
                return isDrag ? nil : event
            }
        }

        /// Whether the press `event` became a drag.
        private func pressed(_ event: NSEvent) -> Bool {
            // unsafe: the window is read during the event's dispatch, while AppKit holds it.
            guard let reader, reader.canDrag, let window = unsafe window, event.window === window,
                  event.modifierFlags.isDisjoint(with: [.command, .shift, .control, .option]),
                  window.contentLayoutRect.contains(event.locationInWindow),
                  bounds.contains(convert(event.locationInWindow, from: nil)),
                  // Not the scroller, nor anything lying over the list.
                  !(window.contentView?.hitTest(event.locationInWindow) is NSScroller),
                  let (node, distance) = reader.anchors.row(at: event.locationInWindow, in: window), node >= 0,
                  let row = reader.rows.first(where: { $0.id == node }),
                  // Nor a folder's chevron, which neither selects nor drags.
                  !row.isFolder || distance >= CGFloat(row.depth) * Self.indentation + Self.chevronWidth else { return false }
            if !reader.selection.contains(node) { reader.select(node) }
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                guard next.type == .leftMouseDragged else {
                    window.postEvent(next, atStart: true)
                    return false
                }
                let distance = hypot(next.locationInWindow.x - event.locationInWindow.x, next.locationInWindow.y - event.locationInWindow.y)
                guard distance >= Self.threshold else { continue }
                begin(OutlineRow.dragged(from: row, in: reader.rows, selection: reader.selection), for: reader, with: event)
                return true
            }
            return false
        }

        private func begin(_ rows: [OutlineRow], for reader: OutlineDragReader, with event: NSEvent) {
            let drag = UUID()
            let nodes = rows.map(\.id)
            let start = convert(event.locationInWindow, from: nil)
            let items = rows.enumerated().map { index, row in
                let item = PromisedItem(row, of: nodes, drag: drag, inspector: reader.inspector, promised: reader.promised)
                let provider = NSFilePromiseProvider(fileType: row.promisedType.identifier, delegate: item)
                // The provider doesn't keep its delegate.
                provider.userInfo = item
                let dragging = NSDraggingItem(pasteboardWriter: provider)
                let size = CGSize(width: 32, height: 32)
                let offset = CGFloat(min(index, Self.maximumDrawnRows - 1)) * 6
                let frame = CGRect(x: start.x - size.width / 2 + offset, y: start.y - size.height / 2 - offset, width: size.width, height: size.height)
                dragging.setDraggingFrame(frame, contents: index < Self.maximumDrawnRows ? NSWorkspace.shared.icon(for: row.promisedType) : nil)
                return dragging
            }
            guard !items.isEmpty else { return }
            let session = beginDraggingSession(with: items, event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = true
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? .copy : []
        }
    }
}
