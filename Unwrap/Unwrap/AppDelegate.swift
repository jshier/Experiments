import AppKit
import ComposableArchitecture
import IssueReporting
import Observation
import UniformTypeIdentifiers

/// Receives archives (Finder, `open -a`, the Dock, the open panel) and shows what the store asks for: the progress
/// window, failure alerts, and quitting once a launch's archives are done.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store(initialState: Archiver.State()) {
        Archiver()
    }

    /// Settings' Command Line pane (a store of its own: it shares nothing with the archives').
    let commandLineStore = Store(initialState: CommandLineSettings.State()) {
        CommandLineSettings()
    }

    /// The archive types Unwrap expands (Info.plist's document types: the system's, and those it imports). Made by its first
    /// reader, off the main actor (``LiveWorkspace``): each is looked up in Launch Services' database.
    nonisolated static let archiveTypes: [UTType] = [
        .zip,
        UTType("com.apple.encrypted-archive"),
        UTType("com.apple.archive"),
        UTType("com.apple.xip-archive"),
        .gzip,
        .bz2,
        UTType("org.tukaani.xz-archive"),
        UTType(importedAs: "com.facebook.zstandard-archive"),
        UTType(importedAs: "org.tukaani.lzma-archive"),
        UTType("public.tar-archive"),
        UTType("org.tukaani.tar-xz-archive"),
        UTType("public.cpio-archive"),
        UTType("com.apple.bom-compressed-cpio"),
        UTType("com.apple.macbinary-archive"),
        UTType("com.apple.binhex-archive"),
        UTType("public.uuencoded-archive"),
        UTType("com.apple.applesingle-archive"),
        UTType("public.z-archive"),
        UTType(importedAs: "org.lz4.lz4-archive"),
        UTType(importedAs: "com.apple.lzfse-archive"),
        UTType("org.7-zip.7-zip-archive"),
        UTType(importedAs: "com.rarlab.rar-archive"),
        UTType("com.stuffit.archive.sit"),
        UTType("com.stuffit.archive.sitx"),
        UTType(importedAs: "org.nongnu.lzip-archive"),
        UTType(importedAs: "org.brotli.brotli-compressed-data"),
        UTType("com.apple.xar-archive"),
        UTType("com.microsoft.cab"),
        UTType(importedAs: "com.jonshier.unwrap.lha-archive"),
        UTType(importedAs: "org.debian.deb-archive"),
        UTType(importedAs: "com.redhat.rpm-archive"),
        UTType(importedAs: "com.jonshier.unwrap.split-archive"),
        UTType(importedAs: "com.jonshier.unwrap.compactpro-archive"),
        UTType(importedAs: "com.jonshier.unwrap.tnef-archive"),
        UTType(importedAs: "com.jonshier.unwrap.dat-file"),
        UTType("com.apple.installer-package-archive"),
        UTType("public.ar-archive"),
    ].compactMap(\.self)

    private lazy var progressWindow = ProgressWindowController(store: store)
    private var launchWindow: HostedWindow?
    /// One window per inspector in the store, by its id.
    private var inspectorWindows: [UUID: HostedWindow] = [:]
    /// The inspector the menu bar's commands act on.
    let mainInspector = MainInspector()
    private var observations: [Task<Void, Never>] = []
    private var terminationSource: any DispatchSourceSignal?
    /// Whether archives were opened at launch: then the app quits when they're done, as Archive Utility does.
    private var launchedWithArchives = false
    private var isLaunching = true
    private lazy var quitting = QuitSequence(store: store, cleanUp: Self.cleanUp)

    func application(_ sender: NSApplication, open urls: [URL]) {
        if isLaunching { launchedWithArchives = true }
        store.send(.archivesOpened(urls))
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before launching ends, so a service that launched the app finds its provider.
        NSApp.servicesProvider = self
    }

    /// The Inspect with Unwrap service (Info.plist's `NSServices`): Finder's context menu and the Services menu open
    /// the selected archives in the inspector, whatever Settings says a double-click does.
    @objc func inspectArchives(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        // unsafe: AppKit's out-parameter for the service's error, valid for the length of this call.
        if let message = receive(pasteboard, as: .inspect) { unsafe error.pointee = message as NSString }
    }

    /// The Expand with Unwrap service: the selected archives expanded, whatever a double-click does.
    @objc func expandArchives(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        // unsafe: as in `inspectArchives`.
        if let message = receive(pasteboard, as: .expand) { unsafe error.pointee = message as NSString }
    }

    /// The file URLs a service was sent, opened for `action` whatever the setting says; the error to report when it
    /// was sent none.
    private func receive(_ pasteboard: NSPasteboard, as action: OpenAction) -> String? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            return String(localized: .serviceNoArchivesSelected)
        }
        // A service that launches the app arrives before launching finishes, as a Finder open does: no launch window,
        // and the app quits once these are done (measured 2026-12-19, macOS 27.3, through `NSPerformService`).
        if isLaunching { launchedWithArchives = true }
        store.send(.serviceInvoked(urls, action))
        return nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        isLaunching = false
        // As the tests' host, the app shows nothing and watches nothing (IssueReporting's check).
        guard !isTesting else { return }
        #if DEBUG
        MapPreviewRenderer.renderIfAsked()
        #endif
        // Launched background-only (Info.plist's `LSBackgroundOnly`), so launching to expand archives left the app the
        // person is in active: LaunchServices brings a launched regular app forward before any of its code runs, and
        // a policy set in `applicationWillFinishLaunching` is too late. Now a regular app (the Dock, the menu bar,
        // the app switcher), still inactive: the progress window comes forward without the keyboard, and the app
        // activates only to ask for something (`comeForward()`).
        NSApp.setActivationPolicy(.regular)
        // What an earlier run left where it was expanding (it crashed, was force quit, or quit without waiting).
        Task(priority: .utility) { await SweepJournal.shared.sweepLeftovers() }
        observe()
        if !launchedWithArchives {
            store.send(.launchWindowRequested)
        }
    }

    /// Makes the app active to ask for something: the open panel, a password or key, a failure alert.
    ///
    /// `NSApp.activate()` isn't enough: activation is cooperative, granted only when the active app yielded to this
    /// one, and the yield Finder or the Dock makes when launching the app was spent on the background-only launch.
    /// Activating on the frontmost app's behalf is granted (measured 2026-12-11, macOS 27.2.1, opened through
    /// `NSWorkspace` as Finder does and with `open` from a terminal).
    static func comeForward() {
        guard !NSApp.isActive else { return }
        if let frontmost = NSWorkspace.shared.frontmostApplication, frontmost != .current {
            NSRunningApplication.current.activate(from: frontmost, options: [])
        } else {
            NSApp.activate()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows && store.isIdle { store.send(.launchWindowRequested) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Quitting mid-expansion cancels every expansion, then waits for what they staged to be removed (Disk removes a
    /// discarded staging directory in the background; quitting earlier would leave it hidden until a later expansion
    /// in that folder sweeps it). Later even with nothing to stop: pruning the journal changes its file, which isn't for
    /// this thread.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitting.begin { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// Quitting's last step, off the main actor.
    private static func cleanUp() async {
        // A preview's file still shown, a drag's items not all asked for.
        await LiveArchiveExpander.shared.discardEverything()
        await LiveArchiveExpander.waitForRemovals()
        await SweepJournal.shared.prune()
    }

    /// Shows or closes the launch window as the store says.
    private func setLaunchWindowVisible(_ isVisible: Bool) {
        if isVisible, launchWindow == nil {
            let content = LaunchView(store: store)
            let window = HostedWindow(
                title: String(localized: .launchWindowTitle), content: content,
                size: CGSize(width: 520, height: 380)
            ) { [store] in store.send(.launchWindowClosed) }
            launchWindow = window
            window.show()
        } else if !isVisible, let window = launchWindow {
            launchWindow = nil
            window.close()
        }
    }

    /// The tab group inspector windows share.
    private static let inspectorTabbing = "Inspector"

    /// Makes a window for each new inspector and closes those of inspectors that are gone. Every inspector is a tab of
    /// one window: those opened together (one panel's choice, one drop, one Finder open) in the archives' order, and
    /// those opened later at the end of the frontmost inspector window's tabs; the first new tab is selected.
    private func updateInspectorWindows(_ ids: [UUID]) {
        let current = Set(ids)
        for (id, window) in inspectorWindows where !current.contains(id) {
            inspectorWindows[id] = nil
            window.close()
        }
        // The tab the next one goes after, so tabs keep the archives' order: the last tab of the frontmost inspector
        // window (one the person dragged out of the group counts as its own window).
        let inspectors = Set(inspectorWindows.values.map { ObjectIdentifier($0.window) })
        let frontmost = NSApp.orderedWindows.first { inspectors.contains(ObjectIdentifier($0)) }
        var lastTab: NSWindow? = frontmost.map { $0.tabbedWindows?.last ?? $0 }
        var first: HostedWindow?
        // The child stores in the state's order (a store's own `id` is the store's, not the inspector's).
        for (id, child) in zip(ids, store.scope(\.inspectors)) where inspectorWindows[id] == nil {
            // No document: its window was closed before this update (the feature is on its way out).
            guard let document = LiveArchiveInspector.shared.document(for: id) else { continue }
            let content = InspectorView(store: child, document: document, id: id) { [store] in store.send(.itemPromised($0)) }
            let window = HostedWindow(
                title: child.name, content: content, size: CGSize(width: 1_100, height: 720),
                minimumSize: CGSize(width: 720, height: 460), autosaveName: lastTab == nil ? "Inspector" : nil,
                tabbingIdentifier: Self.inspectorTabbing, hasSidebar: true, previews: child, toolbar: InspectorToolbar(store: child),
                // Reading waits for this: of archives opened together, the tab in front reads first, the rest when shown.
                becameVisible: { [child] in child.send(.windowBecameVisible) },
                mainChanged: { [child, mainInspector] in mainInspector.windowChanged(isMain: $0, id: id, store: child) }
            ) { [child] in child.send(.closeButtonTapped) }
            // AppKit looks at the file as it takes this: not before reading it was answered, off the main actor.
            window.represent(child.archive) { [model = document.model] in model.hasAnswered }
            inspectorWindows[id] = window
            if let lastTab {
                lastTab.addTabbedWindow(window.window, ordered: .above)
            } else {
                window.show()
            }
            first = first ?? window
            lastTab = window.window
        }
        // Adding tabs selects each; the first new one comes to the front.
        first?.show()
    }

    private func observe() {
        // `SIGTERM` (logout, `kill`) quits as the Quit command does, so expansions clean up. (`signal` takes a C
        // function pointer: here the constant `SIG_IGN`, so the dispatch source below is the only handler.)
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termination.setEventHandler { [weak self] in self?.requestTermination() }
        termination.resume()
        terminationSource = termination

        observations.append(Task { [store, progressWindow] in
            for await isVisible in Observations({ store.isProgressWindowVisible }) {
                progressWindow.setVisible(isVisible)
            }
        })
        observations.append(Task { [store, weak self] in
            for await isVisible in Observations({ store.isLaunchWindowVisible }) {
                self?.setLaunchWindowVisible(isVisible)
            }
        })
        observations.append(Task { [store, weak self] in
            for await ids in Observations({ store.inspectors.map(\.id) }) {
                self?.updateInspectorWindows(ids)
            }
        })
        observations.append(Task { [store, weak self] in
            for await request in Observations({ store.inspectorFocusRequest }) {
                guard let request else { continue }
                self?.inspectorWindows[request.id]?.show()
            }
        })
        observations.append(Task { [store, progressWindow] in
            // A row asking for a password or key needs the keyboard: the app comes forward and the window takes it.
            for await isAsking in Observations({ store.isProgressWindowVisible && store.isAwaitingCredential }) where isAsking {
                progressWindow.focus()
            }
        })
        observations.append(Task { [store] in
            // The queue changes when alerts are added behind the one showing: present each one once.
            var presented: FailureAlert.ID?
            for await alert in Observations({ store.alerts.first }) {
                guard let alert, alert.id != presented else { continue }
                presented = alert.id
                Self.present(alert) { store.send(.alertOKButtonTapped) }
            }
        })
        observations.append(Task { [store, weak self] in
            for await isIdle in Observations({ store.isIdle }) {
                guard isIdle, self?.launchedWithArchives == true else { continue }
                // A moment for a reveal in the Finder to land, and for more archives opened on the heels of these.
                try? await Task.sleep(for: .seconds(1))
                if store.isIdle { self?.requestTermination() }
            }
        })
    }

    /// Quits from a run loop block. `terminate` called on the main queue (from a task or a dispatch source) waits for
    /// `applicationShouldTerminate`'s reply in a nested run loop that doesn't drain the main queue, so the main actor,
    /// and the expansions' cleanup with it, never ran again: a `SIGTERM` mid-expansion hung the app.
    private func requestTermination() {
        RunLoop.main.perform(inModes: [.common]) { [quitting] in
            MainActor.assumeIsolated { quitting.request { NSApp.terminate(nil) } }
        }
    }

    /// Shows `alert` as Archive Utility does, a standalone alert naming the archive. `runModal` runs from a run loop
    /// block, not inside a task, so the main actor's queue (the other expansions' rows) keeps draining under it.
    private static func present(_ alert: FailureAlert, dismissed: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                let panel = NSAlert()
                panel.alertStyle = .warning
                panel.messageText = String(localized: alert.title)
                panel.informativeText = alert.message
                panel.addButton(withTitle: String(localized: .failureAlertOK))
                comeForward()
                panel.runModal()
                dismissed()
            }
        }
    }
}
