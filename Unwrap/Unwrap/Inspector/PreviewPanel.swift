import AppKit
import ComposableArchitecture
import Observation
import QuickLookUI

// The Quick Look panel over an inspector. SwiftUI's `quickLookPreview(_:in:)` takes files that exist; here each is
// extracted as the panel comes to it, so it's AppKit's panel, which shows an item without a file as loading and is told
// when it's there.

/// An inspector's window: the panel finds its controller through the responder chain, which ends here.
final class PreviewingWindow: NSWindow {
    var previews: PreviewPanelController?

    // (`NSObject`'s methods, so not isolated; AppKit calls them on the main thread.)

    override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { previews?.hasItems ?? false }
    }

    override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { previews?.begin() }
    }

    override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { previews?.end() }
    }
}

/// Shows the panel as the inspector's ``Inspector/State/preview`` says, and tells the feature what's done in it.
@MainActor
final class PreviewPanelController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private let store: StoreOf<Inspector>
    /// The window the panel is over, which keeps this.
    private weak var window: NSWindow?
    private var preview: Inspector.Preview?
    private var items: [PanelItem] = []
    /// The panel was asked for, and hasn't been closed from here.
    private var hasOpened = false
    /// The panel is up with this window's items.
    private var isShowing = false
    /// The panel's index is being set, not moved by the person.
    private var isUpdating = false
    private var observing: Task<Void, Never>?
    private var indexObservation: NSKeyValueObservation?
    private var closingObservation: any NSObjectProtocol?

    init(store: StoreOf<Inspector>, window: NSWindow) {
        self.store = store
        self.window = window
        super.init()
        observing = Task { [weak self, store] in
            for await preview in Observations({ store.preview }) {
                self?.update(preview)
            }
        }
    }

    var hasItems: Bool { preview != nil }

    /// The window is closing: so does the panel, if it's this window's.
    func stop() {
        observing?.cancel()
        update(nil)
        letGo()
    }

    private func update(_ new: Inspector.Preview?) {
        let old = preview
        preview = new
        guard let new, !new.isAsking else { return hide() }
        if old?.items != new.items { items = new.items.map { PanelItem(item: $0) } }
        for (item, panelItem) in zip(new.items, items) {
            panelItem.setURL(new.files[item.node]?.url)
        }
        guard isShowing, let panel = QLPreviewPanel.shared() else { return show() }
        if old?.items != new.items {
            reload(panel)
        } else {
            if panel.currentPreviewItemIndex != new.current { setIndex(new.current, of: panel) }
            if old?.files[new.item.node] != new.files[new.item.node] { panel.refreshCurrentPreviewItem() }
        }
    }

    private func show() {
        guard let panel = QLPreviewPanel.shared() else { return }
        // The panel asks the key window's responders for its controller: this window, whose map or outline has the
        // keyboard (a menu's item, too). `begin()` follows.
        if panel.isVisible { panel.updateController() }
        hasOpened = true
        panel.makeKeyAndOrderFront(nil)
    }

    private func hide() {
        guard hasOpened, let panel = QLPreviewPanel.shared() else { return }
        hasOpened = false
        // Another window's by now: it stays. (Without a controller, as when the app was left before it opened, it's this
        // one's still.)
        guard isShowing || panel.currentController == nil else { return }
        isShowing = false
        panel.orderOut(nil)
    }

    // MARK: The panel's control

    func begin() {
        guard let panel = QLPreviewPanel.shared() else { return }
        isShowing = true
        // unsafe: the panel doesn't keep its data source or delegate; `letGo()` clears them, as the panel is given up and
        // as the window that keeps this controller closes.
        unsafe panel.dataSource = self
        unsafe panel.delegate = self
        reload(panel)
        indexObservation = panel.observe(\.currentPreviewItemIndex) { [weak self] _, _ in
            // The panel is changed on the main thread only, where this is called.
            MainActor.assumeIsolated { self?.indexChanged() }
        }
        closingObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteIfClosed() }
        }
    }

    /// The panel closed, or another window took it over: either way, nothing of this one's is shown any more.
    func end() {
        letGo()
        close()
        // Left without a controller, the panel would stay up empty.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                guard let panel = QLPreviewPanel.shared(), panel.isVisible, panel.currentController == nil else { return }
                panel.orderOut(nil)
            }
        }
    }

    /// The panel has nothing of this controller's any more.
    private func letGo() {
        indexObservation = nil
        if let closingObservation { NotificationCenter.default.removeObserver(closingObservation) }
        closingObservation = nil
        // (Not made for this: a panel that nobody asked for has nothing.)
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        // unsafe: as in `begin()`.
        if unsafe panel.dataSource === self { unsafe panel.dataSource = nil }
        if unsafe panel.delegate === self { unsafe panel.delegate = nil }
    }

    private func noteIfClosed() {
        guard let panel = QLPreviewPanel.shared(), !panel.isVisible else { return }
        close()
    }

    /// The person closed the panel. (When the feature did, ``hide()`` got here first.)
    private func close() {
        guard isShowing else { return }
        isShowing = false
        store.send(.previewClosed)
    }

    private func indexChanged() {
        guard isShowing, !isUpdating, let panel = QLPreviewPanel.shared(), items.indices.contains(panel.currentPreviewItemIndex) else { return }
        store.send(.previewIndexChanged(panel.currentPreviewItemIndex))
    }

    private func reload(_ panel: QLPreviewPanel) {
        isUpdating = true
        panel.reloadData()
        isUpdating = false
        if let preview, panel.currentPreviewItemIndex != preview.current { setIndex(preview.current, of: panel) }
        panel.refreshCurrentPreviewItem()
    }

    private func setIndex(_ index: Int, of panel: QLPreviewPanel) {
        isUpdating = true
        defer { isUpdating = false }
        panel.currentPreviewItemIndex = index
    }

    // MARK: Data source and delegate

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> any QLPreviewItem! {
        items.indices.contains(index) ? items[index] : nil
    }

    /// ↑ and ↓ move the selection in the window behind, and the panel follows, as over a Finder window.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, let key = event.specialKey, key == .upArrow || key == .downArrow, let window else { return false }
        if event.type == .keyDown { window.firstResponder?.keyDown(with: event) }
        return event.type == .keyDown || event.type == .keyUp
    }
}

/// One of the panel's items: named from the start, its file there once extracted.
private final class PanelItem: NSObject, QLPreviewItem {
    let previewItemTitle: String!
    private(set) var previewItemURL: URL!

    init(item: PreviewItem) {
        previewItemTitle = item.name
    }

    func setURL(_ url: URL?) {
        previewItemURL = url
    }
}
