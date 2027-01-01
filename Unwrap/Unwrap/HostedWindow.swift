import AppKit
import ComposableArchitecture
import Observation
import SwiftUI

/// A SwiftUI view in an AppKit window the app delegate makes and closes as the store's state says (Unwrap/DESIGN.md,
/// "Windows"). The close button doesn't close it: it tells the store, whose state then removes the window, so a window
/// and its feature always end together.
@MainActor
final class HostedWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let closeRequested: () -> Void
    private let becameVisible: (() -> Void)?
    private let mainChanged: ((Bool) -> Void)?
    private let toolbar: InspectorToolbar?
    private var representing: Task<Void, Never>?

    /// - Parameter previews: The inspector whose files the Quick Look panel shows over this window.
    /// - Parameter becameVisible: Called when the window comes into view: shown on its own, or its tab selected (each
    ///   time; a tab behind others isn't in view).
    /// - Parameter mainChanged: Called when the window becomes the app's main one (true) or stops being it, closing included.
    /// - Parameter toolbar: The window's toolbar: then the view has none of its own.
    init(
        title: String, content: some View, size: CGSize, minimumSize: CGSize? = nil, autosaveName: String? = nil,
        tabbingIdentifier: String? = nil, hasSidebar: Bool = false, previews: StoreOf<Inspector>? = nil, toolbar: InspectorToolbar? = nil,
        becameVisible: (() -> Void)? = nil,
        mainChanged: ((Bool) -> Void)? = nil,
        closeRequested: @escaping () -> Void
    ) {
        self.becameVisible = becameVisible
        self.mainChanged = mainChanged
        self.toolbar = toolbar
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if minimumSize != nil { style.insert(.resizable) }
        // A sidebar (a `NavigationSplitView`'s) runs the window's full height, under the toolbar, as the system's do.
        if hasSidebar { style.insert(.fullSizeContentView) }
        let frame = CGRect(origin: .zero, size: size)
        if let previews {
            let window = PreviewingWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
            window.previews = PreviewPanelController(store: previews, window: window)
            self.window = window
        } else {
            window = NSWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
        }
        self.closeRequested = closeRequested
        super.init()
        window.title = title
        if let tabbingIdentifier {
            // Windows of the kind can be tabs of one another (the app adds each new one to a group; Window › Merge All
            // Windows; a tab dragged out is a window of its own).
            window.tabbingIdentifier = tabbingIdentifier
            window.tabbingMode = .automatic
        }
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: content)
        // Nothing of the view's in the title bar: a split view's own toolbar would take this one's place.
        if toolbar != nil { hosting.sceneBridgingOptions = [] }
        window.contentView = hosting
        window.toolbar = toolbar?.toolbar
        if let minimumSize { window.contentMinSize = minimumSize }
        window.delegate = self
        // A fixed-size window fits its content; a resizable one starts at its default size.
        if minimumSize == nil, let hosting = window.contentView { window.setContentSize(hosting.fittingSize) }
        let restored = autosaveName.map { window.setFrameUsingName($0) } ?? false
        if !restored { window.center() }
        if let autosaveName { window.setFrameAutosaveName(autosaveName) }
    }

    func show() {
        AppDelegate.comeForward()
        window.makeKeyAndOrderFront(nil)
    }

    /// Shows `file`'s icon and path in the title bar once `isReady`, or never if the window closes first.
    func represent(_ file: URL, once isReady: @escaping @MainActor @Sendable () -> Bool) {
        representing = Task { [weak window] in
            for await isReady in Observations({ isReady() }) where isReady {
                window?.representedURL = file
                return
            }
        }
    }

    func close() {
        representing?.cancel()
        toolbar?.stop()
        (window as? PreviewingWindow)?.previews?.stop()
        window.delegate = nil
        mainChanged?(false)
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeRequested()
        return false
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        noteIfVisible()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        noteIfVisible()
    }

    func windowDidBecomeMain(_ notification: Notification) {
        mainChanged?(true)
    }

    func windowDidResignMain(_ notification: Notification) {
        mainChanged?(false)
    }

    /// Tells `becameVisible` once the event that may have shown the window is over: adding tabs selects each in turn
    /// (`AppDelegate.updateInspectorWindows`), so only the one still selected, on screen and not covered, counts.
    private func noteIfVisible() {
        guard becameVisible != nil else { return }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let becameVisible = self.becameVisible else { return }
                let window = self.window
                let isSelectedTab = window.tabGroup?.selectedWindow.map { $0 === window } ?? true
                guard window.isVisible, window.occlusionState.contains(.visible), isSelectedTab else { return }
                becameVisible()
            }
        }
    }
}
