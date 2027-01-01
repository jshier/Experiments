import Foundation
import Testing
import XCTest

/// The app as a person meets it, driven through XCUIAutomation, one suite per level of the app: each launches the app
/// once (``AppSession``) at that level, and its tests share it, leaving the screen as they found it. Tests reach the
/// app through its screens (`Support/`), never through queries or identifiers of their own.
///
/// Serialized: every suite drives the one app the runner launches (XCUIApplication is a proxy for the target app, and
/// macOS runs one instance of it), so two at once would drive each other's windows: every suite says so itself (the
/// parent's trait didn't keep the suites' tests apart in Xcode 27.3's runs), and the scheme runs one runner process.
/// Every wait returns when the app shows what it waits for; the timeouts only bound a failure.
@Suite(.serialized, .enabled(if: UITestArchives.isAvailable, "needs Tools/test-data fetch archive-coverage, run with mise run test --ui (it makes the folder the app works in)"))
struct UnwrapUITests {}

extension UnwrapUITests {
    @MainActor
    @Suite(.serialized, .appSession())
    struct LaunchWindowTests {
        @Test func `a plain launch offers expanding and inspecting`() throws {
            let window = try AppSession.require().app.launchWindow
            #expect(window.expandArea.appears())
            #expect(window.inspectArea.exists)
            #expect(window.expandButton.label == "Choose Archives…")
            #expect(window.inspectButton.label == "Choose Archives…")
            #expect(window.expandButton.isEnabled && window.inspectButton.isEnabled)
        }
    }

    /// An archive opened in the inspector from the Finder (the Settings choice): `ditto`'s ZIP of the coverage tree.
    @MainActor
    @Suite(.serialized, .appSession(opening: "tree-ditto.zip", as: .inspect, arguments: ["-MapPanProbe", "YES"]))
    struct InspectorTests {
        /// Every entry: the tree's 2,171 and `ditto`'s AppleDouble entries under `__MACOSX`.
        static let entries = 2_185

        private func inspector() throws -> InspectorWindow {
            let inspector = try AppSession.require().app.inspector
            try #require(inspector.waitUntilRead(entries: Self.entries), "status: \(inspector.status.descriptionIfPresent)")
            return inspector
        }

        @Test func `the whole archive is read into the map`() throws {
            let inspector = try inspector()
            #expect(inspector.map.exists)
            #expect(inspector.extractButton.isEnabled)
        }

        @Test func `the outline shows the archive's folders`() throws {
            let inspector = try inspector()
            try #require(inspector.showOutline())
            defer { #expect(inspector.hideOutline()) }
            #expect(inspector.outlineRow(named: "tree").appears(), "\(inspector.outline.descriptionIfPresent)")
        }

        /// The outline is the window's sidebar: its trailing edge drags to resize it.
        @Test func `the outline's edge resizes it`() throws {
            let inspector = try inspector()
            try #require(inspector.showOutline())
            defer { #expect(inspector.hideOutline()) }
            let before = inspector.outline.frame.width
            let edge = inspector.outline.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: 1, dy: 0))
            edge.click(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 80, dy: 0)))
            let after = inspector.outline.frame.width
            #expect(after > before + 40, "the outline was \(before) pt wide, then \(after) pt")
            edge.withOffset(CGVector(dx: after - before, dy: 0)).click(forDuration: 0.1, thenDragTo: edge)
        }

        @Test func `a search counts its matches, and ends cleanly`() throws {
            let inspector = try inspector()
            inspector.search(for: "long-names")
            #expect(inspector.waitForMatches(1), "status: \(inspector.status.descriptionIfPresent)")
            inspector.clearSearch()
            #expect(inspector.waitUntilNotSearching(), "status: \(inspector.status.descriptionIfPresent)")
            #expect(inspector.waitUntilRead(entries: Self.entries))
        }

        @Test func `a search lists its matches in the outline`() throws {
            let inspector = try inspector()
            try #require(inspector.showOutline())
            defer { #expect(inspector.hideOutline()) }
            inspector.search(for: "long-names")
            defer {
                inspector.clearSearch()
                #expect(inspector.waitUntilNotSearching())
            }
            #expect(inspector.outlineRow(named: "long-names").appears(), "\(inspector.outline.descriptionIfPresent)")
        }

        /// The middle of the map is inside `tree` (nearly all the bytes): scrolling away zooms into it, toward goes
        /// back to where the map opened.
        @Test func `scrolling zooms into the folder under the pointer, and back out`() throws {
            let inspector = try inspector()
            try #require(inspector.waitUntilZoomed(false))
            inspector.scrollMap(steps: 1)
            #expect(inspector.waitUntilZoomed(true))
            // Two steps: one may leave it at 1.03× (``InspectorWindow/scrollMap(steps:)``).
            inspector.scrollMap(steps: -1)
            inspector.scrollMap(steps: -1)
            #expect(inspector.waitUntilZoomed(false))
        }

        /// A drag across the zoomed map, at a person's speed (about a second), XCUIAutomation's real pointer events: the
        /// map follows the pointer from the drag's first move, not all at once when the button comes up (the app's pan
        /// probe, `-MapPanProbe`, reports how long the pan followed it).
        @Test func `dragging the zoomed map pans it as the pointer moves`() throws {
            let inspector = try inspector()
            inspector.scrollMap(steps: 2)
            try #require(inspector.waitUntilZoomed(true))
            defer {
                inspector.enclosingFolderButton.click()
                #expect(inspector.waitUntilZoomed(false))
            }
            let start = inspector.map.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.6))
            let end = inspector.map.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4))
            // `click`, the mouse's: `press(forDuration:thenDragTo:…)` is touch, and posts nothing on the Mac.
            start.click(forDuration: 0.05, thenDragTo: end, withVelocity: 300, thenHoldForDuration: 0.3)
            let followed = try #require(inspector.panFollowed, "no pan reported: \(inspector.panProbe.descriptionIfPresent)")
            // The drag moves for over a second; held back to mouse-up, a pan follows for none of it.
            #expect(followed > 0.5, "the pan followed the pointer for \(followed) s")
            // A pan is no click: nothing was selected.
            #expect(inspector.waitForExtractTitle("Extract All"), "\(inspector.extractButton.descriptionIfPresent)")
        }

        /// With the default settings a scroll zooms, and with ⌘ held it moves the map instead (``MapScrolling``).
        @Test func `a scroll with Command held moves the zoomed map`() throws {
            let inspector = try inspector()
            inspector.scrollMap(steps: 2)
            try #require(inspector.waitUntilZoomed(true))
            defer {
                inspector.enclosingFolderButton.click()
                #expect(inspector.waitUntilZoomed(false))
            }
            let before = try #require(inspector.mapOrigin, "no origin probe")
            XCUIElement.perform(withKeyModifiers: .command) {
                inspector.map.scroll(byDeltaX: 0, deltaY: 40)
            }
            try #require(inspector.waitUntilMoved(from: before), "the map stayed at \(before)")
            // Moved up or down, not zoomed: a zoom at the pointer moves the origin sideways too.
            let after = try #require(inspector.mapOrigin)
            #expect(after.split(separator: ",").first == before.split(separator: ",").first, "from \(before) to \(after)")
        }

        /// A click (the button up where it went down) selects the item under the pointer; Escape clears it.
        @Test func `a click on the map selects the item under it`() throws {
            let inspector = try inspector()
            try #require(inspector.waitForExtractTitle("Extract All"), "\(inspector.extractButton.descriptionIfPresent)")
            inspector.map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            #expect(inspector.waitForExtractTitle("Extract Item"), "\(inspector.extractButton.descriptionIfPresent)")
            inspector.map.typeKey(.escape, modifierFlags: [])
            #expect(inspector.waitForExtractTitle("Extract All"), "\(inspector.extractButton.descriptionIfPresent)")
        }
    }

    /// The inspector's toolbar, customized as a person does. (A toolbar of the tests' own, `-InspectorToolbar`, so that the person's arrangement
    /// isn't touched; mise.toml's run_ui removes it.)
    @MainActor
    @Suite(.serialized, .appSession(opening: "tree-ditto.zip", as: .inspect, arguments: ["-InspectorToolbar", "UITests"]))
    struct InspectorToolbarTests {
        @Test func `a button dragged out of the toolbar is gone, and its command stays`() throws {
            let inspector = try AppSession.require().app.inspector
            try #require(inspector.waitUntilRead(entries: InspectorTests.entries), "status: \(inspector.status.descriptionIfPresent)")
            try #require(inspector.outlineToggle.exists && inspector.extractButton.exists && inspector.searchField.exists)
            attachPicture(of: inspector, named: "Icons")
            // Where they are, before the sheet shows others like them.
            let outlineToggle = inspector.outlineToggle.frame, searchField = inspector.searchField.frame

            inspector.choose("Customize Toolbar…", in: "View")
            try #require(inspector.customizationSheet.appears(), "no sheet")
            attachPicture(of: inspector, named: "Customizing")
            inspector.dragOutOfToolbar(itemAt: outlineToggle)
            inspector.dragOutOfToolbar(itemAt: searchField)
            inspector.customizationSheet.popUpButtons.firstMatch.click()
            inspector.app.application.menuItems["Icon and Text"].click()
            inspector.customizationSheet.buttons["Done"].click()
            try #require(inspector.customizationSheet.disappears())
            attachPicture(of: inspector, named: "Icons and text, two items fewer")
            #expect(inspector.outlineToggle.disappears(), "\(inspector.toolbar.descriptionIfPresent)")
            #expect(inspector.searchField.disappears(), "\(inspector.toolbar.descriptionIfPresent)")
            #expect(inspector.extractButton.exists, "\(inspector.toolbar.descriptionIfPresent)")

            // ⌘L without the button, and the menu's command.
            #expect(inspector.showOutline())
            inspector.choose("Hide Outline", in: "View")
            #expect(inspector.outline.disappears())
            // ⌘F brings the search field back.
            inspector.app.application.typeKey("f", modifierFlags: .command)
            try #require(inspector.searchField.appears(), "\(inspector.toolbar.descriptionIfPresent)")
            inspector.searchField.typeText("long-names")
            #expect(inspector.waitForMatches(1), "status: \(inspector.status.descriptionIfPresent)")
            inspector.clearSearch()
            #expect(inspector.waitUntilNotSearching())
        }

        private func attachPicture(of inspector: InspectorWindow, named name: String) {
            let picture = XCTAttachment(screenshot: inspector.app.application.windows.firstMatch.screenshot())
            picture.name = name
            picture.lifetime = .keepAlways
            XCTContext.runActivity(named: name) { $0.add(picture) }
        }
    }

    /// A password-protected Apple archive (profile 5) opened in the inspector.
    @MainActor
    @Suite(.serialized, .appSession(opening: "tree-p5-none-4m.aea", as: .inspect))
    struct InspectorCredentialTests {
        @Test func `the password is asked for, again after a wrong one`() throws {
            let app = try AppSession.require().app
            let prompt = app.credentialPrompt
            try #require(prompt.field.appears())
            prompt.enter("wrong")
            #expect(prompt.retryNote.appears(), "\(app.application.windows.firstMatch.descriptionIfPresent)")
            try prompt.enter(UITestArchives.text("password.txt"))
            #expect(app.inspector.waitUntilRead(entries: 2_171), "status: \(app.inspector.status.descriptionIfPresent)")
        }
    }

    /// Expanding from the running app (File › Expand Archive…). Opened from the Finder at launch, the app quits once
    /// the expansion is done, before XCUIAutomation can attach (``UnwrapApp/launch(opening:as:)``): the unit tests
    /// cover quitting.
    @MainActor
    @Suite(.serialized, .appSession())
    struct ExpandTests {
        @Test func `an archive chosen in the open panel expands beside itself`() throws {
            let app = try AppSession.require().app
            let archive = try UITestArchives.file("tree-raw.aar")
            let work = archive.deletingLastPathComponent()
            try app.choose(archive, as: .expand)
            let expanded = work.appending(path: "tree-raw")
            try #require(app.waitForItem(at: expanded))
            // Beside the archive, nothing but what it held (no staging left; the work folder holds other suites' archives).
            let names = try FileManager.default.contentsOfDirectory(atPath: work.path).filter { $0.hasPrefix("tree-raw") || $0.hasPrefix(".") }
            #expect(names.sorted() == ["tree-raw", "tree-raw.aar"])
            #expect(try FileManager.default.subpathsOfDirectory(atPath: expanded.path).count == 2_170)
        }
    }
}

extension UnwrapUITests {
    /// Several archives chosen at once in the open panel: inspected, they share one window as its tabs; expanded,
    /// each expands beside itself.
    @MainActor
    @Suite(.serialized, .appSession())
    struct ManyArchivesTests {
        @Test func `archives inspected together open as tabs of one window`() throws {
            let app = try AppSession.require().app
            let folder = try UITestArchives.file("inspect-pair")
            try app.choose(allIn: folder, names: UITestArchives.pairNames, as: .inspect)
            let tabs = app.application.windows.firstMatch.tabGroups.firstMatch
            try #require(tabs.appears(), "no window tabs: \(app.application.windows.firstMatch.debugDescription)")
            #expect(app.windowTabs.sorted() == UITestArchives.pairNames, "\(tabs.debugDescription)")
            // One window for both (the launch window closed when the inspectors opened).
            #expect(app.windowTitles.filter(UITestArchives.pairNames.contains).count == 1, "\(app.windowTitles)")
            // The tab in front reads (Extract waits for the whole catalog); the one behind reads once it's selected,
            // not before: it never would if selecting a tab didn't reach its inspector.
            let extract = app.inspector.extractButton
            #expect(extract.isEnabled || extract.wait(for: \.isEnabled, toEqual: true, timeout: UnwrapApp.timeout), "\(extract.descriptionIfPresent)")
            let window = app.application.windows.firstMatch
            let front = window.title
            let other = try #require(tabs.tabs.allElementsBoundByIndex.first { $0.title != front }, "\(tabs.debugDescription)")
            let otherTitle = other.title
            other.click()
            #expect(window.title == otherTitle || window.wait(for: \.title, toEqual: otherTitle, timeout: UnwrapApp.timeout), "\(window.title)")
            #expect(extract.isEnabled || extract.wait(for: \.isEnabled, toEqual: true, timeout: UnwrapApp.timeout), "\(extract.descriptionIfPresent)")
            app.application.typeKey("w", modifierFlags: [.command, .option])
        }

        @Test func `archives expanded together each expand beside themselves`() throws {
            let app = try AppSession.require().app
            let folder = try UITestArchives.file("expand-pair")
            try app.choose(allIn: folder, names: UITestArchives.pairNames, as: .expand)
            // As Archive Utility names them: the `.aar`'s several top-level items in a folder named after it, the ZIP's
            // one top-level folder (`tree`) moved out as itself.
            for (name, expanded) in zip(UITestArchives.pairNames, ["tree-lzfse-1m", "tree"]) {
                #expect(app.waitForItem(at: folder.appending(path: expanded)), "\(name) didn't expand to \(expanded)")
            }
        }
    }
}
