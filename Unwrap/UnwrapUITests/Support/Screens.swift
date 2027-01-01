import Foundation
import XCTest

/// The window a plain launch shows.
@MainActor
struct LaunchWindow {
    let app: UnwrapApp

    var expandArea: XCUIElement { app.application.element(AccessibilityID.Launch.expand) }
    var inspectArea: XCUIElement { app.application.element(AccessibilityID.Launch.inspect) }
    var expandButton: XCUIElement { expandArea.buttons.firstMatch }
    var inspectButton: XCUIElement { inspectArea.buttons.firstMatch }
}

/// An inspector's window: the map, the outline beside it, search, and the status line.
@MainActor
struct InspectorWindow {
    let app: UnwrapApp

    private var root: XCUIApplication { app.application }

    var map: XCUIElement { root.element(AccessibilityID.Inspector.map) }
    /// How long the last pan followed the pointer, in seconds ("none" before one): the app's pan probe, there only
    /// when launched with `-MapPanProbe YES`.
    var panFollowed: Double? {
        panProbe.appears() ? Double(panProbe.label) : nil
    }

    var panProbe: XCUIElement { root.element(AccessibilityID.Inspector.panProbe) }

    /// Where the map is ("x,y", its origin): the pan probe's second element.
    var mapOrigin: String? {
        let probe = root.element(AccessibilityID.Inspector.originProbe)
        return probe.appears() ? probe.label : nil
    }

    /// Whether the map moves from `origin`, waiting for it to.
    func waitUntilMoved(from origin: String) -> Bool {
        let probe = root.element(AccessibilityID.Inspector.originProbe)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", origin), object: probe)
        return XCTWaiter().wait(for: [moved], timeout: UnwrapApp.timeout) == .completed
    }

    var outline: XCUIElement { root.element(AccessibilityID.Inspector.outline) }
    var extractButton: XCUIElement { root.element(AccessibilityID.Inspector.extract) }

    /// Whether File › Extract reads `title` ("Extract All" with nothing selected, "Extract Item" with one item), waiting for it to. (The toolbar's
    /// button reads "Extract" whatever is selected.)
    func waitForExtractTitle(_ title: String) -> Bool {
        root.menuBars.menuItems[title].appears()
    }

    /// Takes the item at `frame` (on the screen) out of the toolbar, while the customization sheet is open: dropped on the sheet.
    func dragOutOfToolbar(itemAt frame: CGRect) {
        let window = root.windows.firstMatch, origin = window.frame.origin
        let place = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y))
        place.click(forDuration: 0.3, thenDragTo: customizationSheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)), withVelocity: 600, thenHoldForDuration: 0.3)
    }

    var outlineToggle: XCUIElement { root.element(AccessibilityID.Inspector.outlineToggle) }
    var toolbar: XCUIElement { root.windows.firstMatch.toolbars.firstMatch }
    /// The sheet that View › Customize Toolbar… opens.
    var customizationSheet: XCUIElement { root.sheets.firstMatch }

    /// Chooses `item` in the menu bar's `menu`.
    func choose(_ item: String, in menu: String) {
        root.menuBars.menuBarItems[menu].click()
        root.menuBars.menuItems[item].click()
    }

    /// (The Help menu has a search field too.)
    var searchField: XCUIElement { root.windows.firstMatch.searchFields.firstMatch }
    var status: XCUIElement { root.element(AccessibilityID.Inspector.status) }
    var enclosingFolderButton: XCUIElement { root.element(AccessibilityID.Inspector.enclosingFolder) }

    /// Whether the map shows a folder it zoomed into (the toolbar's way back is enabled), waiting for it to say so.
    func waitUntilZoomed(_ isZoomed: Bool) -> Bool {
        let button = enclosingFolderButton
        return button.isEnabled == isZoomed || button.wait(for: \.isEnabled, toEqual: isZoomed, timeout: UnwrapApp.timeout)
    }

    /// Scrolls over the middle of the map, away from the person (`steps` > 0: into the folder there) or toward them
    /// (back out), 50 points a step. XCUIAutomation's scroll is precise events adding up to the points given, one or
    /// several (measured: 50 points as one event or two of 25), and the map caps each event's zoom at 1.25× in and
    /// 0.8× out: a step zooms in between 1.25× and 1.28×, and out by 0.8× or more, so going back out takes two steps
    /// (the zoom stops at 1).
    func scrollMap(steps: Int) {
        map.scroll(byDeltaX: 0, deltaY: CGFloat(steps) * 50)
    }

    /// Waits until the whole archive is read: `entries` counted on the status line.
    func waitUntilRead(entries: Int) -> Bool {
        root.element(AccessibilityID.Inspector.status, textMatching: "\(Self.escaped(UnwrapApp.formatted(entries))) items.*").appears()
    }

    /// Shows the outline (⌘L) unless it's shown.
    func showOutline() -> Bool {
        if !outline.exists { root.typeKey("l", modifierFlags: .command) }
        return outline.appears()
    }

    /// Hides the outline (⌘L) if it's shown.
    func hideOutline() -> Bool {
        if outline.exists { root.typeKey("l", modifierFlags: .command) }
        return outline.disappears()
    }

    /// The outline's row for the item named `name` (a row's label starts with its name, then its size).
    func outlineRow(named name: String) -> XCUIElement {
        outline.element(textMatching: "\(Self.escaped(name))\\b.*")
    }

    /// Searches names for `text`, as typed after ⌘F (replacing what was searched).
    func search(for text: String) {
        root.typeKey("f", modifierFlags: .command)
        if !isSearchFieldEmpty { searchField.typeKey("a", modifierFlags: .command) }
        searchField.typeText(text)
    }

    /// Ends the search: the field emptied, as Escape does in it.
    func clearSearch() {
        guard !isSearchFieldEmpty else { return }
        searchField.typeKey(.escape, modifierFlags: [])
    }

    /// Whether the search field is empty (its value is its placeholder then, or nothing).
    private var isSearchFieldEmpty: Bool {
        let text = searchField.value as? String ?? ""
        return text.isEmpty || text == searchField.placeholderValue
    }

    /// Waits until the status line counts `count` matches.
    func waitForMatches(_ count: Int) -> Bool {
        root.element(AccessibilityID.Inspector.status, textMatching: ".*\\b\(Self.escaped(UnwrapApp.formatted(count))) match(es)?\\b.*").appears()
    }

    /// Waits until the status line counts no matches (not searching).
    func waitUntilNotSearching() -> Bool {
        root.element(AccessibilityID.Inspector.status, textMatching: ".*\\bmatch(es)?\\b.*").disappears()
    }

    static func escaped(_ text: String) -> String {
        NSRegularExpression.escapedPattern(for: text)
    }
}

/// The prompt for a password or key, in the progress window or an inspector's window.
@MainActor
struct CredentialPrompt {
    let app: UnwrapApp

    var field: XCUIElement { app.application.element(AccessibilityID.Credential.field) }
    /// The note a wrong answer shows ("That password didn’t open the archive. Try again.").
    var retryNote: XCUIElement { app.application.element(textMatching: "That .* didn’t (open|sign) the archive\\. Try again\\.") }

    /// Types `text` and submits it (Return), as a person pastes and enters a password or key.
    func enter(_ text: String) {
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text + "\n")
    }
}
