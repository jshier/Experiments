import Foundation
import Testing
import XCTest

/// The app under test, and the screens tests reach through it: tests call these (`app.inspector.search(for:)`), never
/// queries or identifiers of their own, so a view's change is fixed here once.
@MainActor
struct UnwrapApp {
    /// What the app does with archives opened from the Finder (the Settings choice, its `OpenAction` default).
    enum OpenAction: String, Sendable {
        case expand
        case inspect
    }

    /// How long a wait may take before it fails: a hang detector, not a delay (waits return as soon as the app shows
    /// what they wait for).
    static let timeout: TimeInterval = 15

    let application: XCUIApplication

    /// Launches the app as the Finder does: opening `archive`, or with nothing (the launch window).
    ///
    /// Arguments the app reads as defaults (NSArgumentDomain) keep it from opening Finder windows and pin its language
    /// and number formats (what the screens' labels are matched against). `XCUIApplication.open(_:)` launches a new
    /// instance with those arguments and the archive (`application(_:open:)` before launching finishes), even when
    /// one is running (measured, Xcode 27.3: the archive went to a second process), so it's only the launch, never
    /// a way to hand a running app another archive (``choose(_:as:)`` is); AppKit doesn't open paths given as
    /// arguments. Only for what keeps the app running (the inspector, a prompt): `open(_:)` waits to set up its
    /// session with the app, and an app that expands and quits first makes it wait out its 60 s timeout.
    static func launch(opening archive: URL? = nil, as action: OpenAction = .expand, arguments: [String] = []) -> UnwrapApp {
        let application = XCUIApplication()
        application.launchArguments = [
            "-RevealsExpandedItems", "NO",
            "-OpenAction", action.rawValue,
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ] + arguments
        if let archive {
            application.open(archive)
        } else {
            application.launch()
        }
        return UnwrapApp(application: application)
    }

    /// Opens every archive in `folder` at once (`names`, the files it holds), as ``choose(_:as:sourceLocation:)`` opens
    /// one: Go to Folder shows the folder, → moves into its column, and Select All (⌘A) chooses its files.
    func choose(allIn folder: URL, names: [String], as action: OpenAction, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try choose(folder, as: action, selectingAll: names, sourceLocation: sourceLocation)
    }

    /// Opens `archive` in the running app as a person does: File › Expand Archive… (⌘O) or Inspect Archive… (⇧⌘O),
    /// then the panel's Go to Folder (⇧⌘G) with its path, and the panel's default button.
    func choose(_ archive: URL, as action: OpenAction, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try choose(archive, as: action, selectingAll: nil, sourceLocation: sourceLocation)
    }

    private func choose(_ path: URL, as action: OpenAction, selectingAll names: [String]?, sourceLocation: SourceLocation) throws {
        application.typeKey("o", modifierFlags: action == .inspect ? [.command, .shift] : .command)
        // The panel's window, titled as the app titles it (AppDelegate.chooseArchives).
        let title = action == .inspect ? "Inspect Archive" : "Expand Archive"
        let panel = application.windows.matching(NSPredicate(format: "title == %@", title)).firstMatch
        try #require(panel.appears(), "no “\(title)” panel; windows: \(windowTitles)", sourceLocation: sourceLocation)
        // Go to Folder takes the keyboard: the path is typed where it focuses, and Return goes there, selecting the
        // file. The panel's default button (its prompt, AppDelegate.chooseArchives) is enabled once the selection is.
        panel.typeKey("g", modifierFlags: [.command, .shift])
        try #require(panel.sheets.firstMatch.appears(), "no Go to Folder sheet: \(panel.descriptionIfPresent)", sourceLocation: sourceLocation)
        // A folder's path ends in `/`, or Go to Folder selects the folder in its parent instead of going into it (and
        // Select All then chooses the parent's archives).
        application.typeText(path.path + (names == nil ? "\n" : "/\n"))
        try #require(panel.sheets.firstMatch.disappears(), "Go to Folder stayed: \(panel.descriptionIfPresent)", sourceLocation: sourceLocation)
        if let names, let first = names.first {
            // The folder's files are shown (they're nowhere else). The panel is in column view: Go to Folder selects the
            // folder in its parent's column, focus stays there (Select All would choose the parent's archives), and →
            // moves into the folder's column, as a person would; then Select All. (Not a click on a file: its column
            // can lie past the panel's visible area. Not a view change: the panel keeps it in the app's defaults, which
            // the installed app shares.)
            let stem = (first as NSString).deletingPathExtension
            let file = panel.descendants(matching: .any).matching(
                NSPredicate(format: "value BEGINSWITH %@ OR title BEGINSWITH %@ OR label BEGINSWITH %@", stem, stem, stem)
            ).firstMatch
            try #require(file.appears(), "not in \(path.lastPathComponent): \(panel.debugDescription)", sourceLocation: sourceLocation)
            panel.typeKey(.rightArrow, modifierFlags: [])
            panel.typeKey("a", modifierFlags: .command)
        }
        let open = panel.buttons[action == .inspect ? "Inspect" : "Expand"]
        try #require(open.isEnabled || open.wait(for: \.isEnabled, toEqual: true, timeout: Self.timeout), "\(open.descriptionIfPresent)", sourceLocation: sourceLocation)
        open.click()
        try #require(panel.disappears(), "the panel stayed: \(panel.descriptionIfPresent)", sourceLocation: sourceLocation)
    }

    /// The app's windows, by title, for failure messages.
    var windowTitles: [String] {
        application.windows.allElementsBoundByIndex.map(\.title)
    }

    /// Waits for `url` to exist (what an expansion publishes, at once: it's staged hidden and moved into place).
    /// XCTest's waiter checks it: nothing the app shows says a quick expansion ended.
    func waitForItem(at url: URL) -> Bool {
        let exists = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: url.path) }, object: nil)
        return XCTWaiter().wait(for: [exists], timeout: Self.timeout) == .completed
    }

    var launchWindow: LaunchWindow { LaunchWindow(app: self) }
    /// The frontmost inspector window.
    var inspector: InspectorWindow { InspectorWindow(app: self) }
    var credentialPrompt: CredentialPrompt { CredentialPrompt(app: self) }

    /// The tabs of the frontmost window's tab bar (AppKit's window tabs), by title.
    var windowTabs: [String] {
        application.windows.firstMatch.tabGroups.firstMatch.tabs.allElementsBoundByIndex.map(\.title)
    }

    /// Waits for the app to quit by itself (as it does once the archives it was launched with are expanded).
    func waitUntilQuit() -> Bool {
        application.wait(for: .notRunning, timeout: Self.timeout)
    }

    func terminate() {
        guard application.state != .notRunning else { return }
        application.terminate()
    }

    /// Numbers as the app shows them (`-AppleLocale en_US` at launch), whatever the runner's locale.
    static func formatted(_ number: Int) -> String {
        number.formatted(.number.locale(Locale(identifier: "en_US")))
    }
}

extension XCUIElement {
    /// The descendant with `identifier`, whatever its kind (SwiftUI's containers are groups, its lists outlines or
    /// tables).
    func element(_ identifier: String) -> XCUIElement {
        descendants(matching: .any)[identifier]
    }

    /// The first descendant whose text matches `pattern` (an ICU regular expression over the whole text), with
    /// `identifier` when given. Text is the label or the value: on macOS a static text's string is its value, and a
    /// control's its label.
    func element(_ identifier: String? = nil, textMatching pattern: String) -> XCUIElement {
        let text = NSPredicate(format: "label MATCHES %@ OR value MATCHES %@", pattern, pattern)
        let predicate = identifier.map { NSCompoundPredicate(andPredicateWithSubpredicates: [NSPredicate(format: "identifier == %@", $0), text]) } ?? text
        return descendants(matching: .any).matching(predicate).firstMatch
    }

    /// The element's text: its label, or its value when it has no label (static texts).
    var text: String {
        label.isEmpty ? (value as? String ?? "") : label
    }

    /// The element and what's in it, or that it isn't shown, for failure messages: reading a missing element is a
    /// failure of its own that ends the runner's process (XCUIAutomation's), and with it every test after.
    var descriptionIfPresent: String {
        exists ? debugDescription : "(not shown)"
    }

    /// Waits for the element with the app's timeout. One look first: XCUIAutomation's waits make their first check a
    /// second after they start (measured, Xcode 27.3), and every action already waited for the app to go idle, so
    /// what an action shows is usually there at once.
    func appears() -> Bool {
        exists || waitForExistence(timeout: UnwrapApp.timeout)
    }

    /// Waits for the element to go away with the app's timeout (one look first, as ``appears()``).
    func disappears() -> Bool {
        !exists || waitForNonExistence(timeout: UnwrapApp.timeout)
    }
}
