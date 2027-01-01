import AppKit
import BytesTesting
import Clocks
import ComposableArchitecture
import Foundation
import Testing
import Unwrap

/// The inspector's toolbar without a window: its items, what they show of the feature's state, and what they do.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct InspectorToolbarTests {
    private func makeStore(_ change: (inout Inspector.State) -> Void = { _ in }) -> StoreOf<Inspector> {
        var state = Inspector.State(id: UUID(), archive: URL(filePath: "/archives/Photos.zip"))
        change(&state)
        return Store(initialState: state) {
            Inspector()
                .environment(\.archiveInspector, ScriptedInspector())
                .environment(\.continuousClock, ControlledClock())
        }
    }

    /// A toolbar of the test's own: nothing is read from, or saved with, another's arrangement.
    private func makeToolbar(_ store: StoreOf<Inspector>) -> InspectorToolbar {
        let toolbar = InspectorToolbar(store: store, identifier: UUID().uuidString)
        toolbar.toolbar.autosavesConfiguration = false
        return toolbar
    }

    private func item(_ identifier: String, of toolbar: InspectorToolbar, isInserted: Bool = true) throws -> NSToolbarItem {
        try #require(toolbar.toolbar(toolbar.toolbar, itemForItemIdentifier: NSToolbarItem.Identifier(identifier), willBeInsertedIntoToolbar: isInserted))
    }

    private func button(_ identifier: String, of toolbar: InspectorToolbar) throws -> NSButton {
        try #require(item(identifier, of: toolbar).view as? NSButton)
    }

    @Test func `it can be customized, and each item has a symbol and a name`() throws {
        let toolbar = makeToolbar(makeStore())
        defer { toolbar.stop() }
        #expect(toolbar.toolbar.allowsUserCustomization)
        #expect(toolbar.toolbar.allowsDisplayModeCustomization)
        let allowed = Set(toolbar.toolbarAllowedItemIdentifiers(toolbar.toolbar))
        #expect(allowed.isSuperset(of: toolbar.toolbarDefaultItemIdentifiers(toolbar.toolbar)))
        for identifier in ["outline", "enclosingFolder", "colorBy", "extract", "search"] {
            // In the toolbar and in the customization sheet.
            for isInserted in [true, false] {
                let item = try item(identifier, of: toolbar, isInserted: isInserted)
                #expect(!item.label.isEmpty && item.paletteLabel == item.label || identifier == "search", "\(identifier)")
            }
        }
        // A symbol that isn't there would leave an empty image.
        for identifier in ["outline", "enclosingFolder", "extract"] {
            #expect(try button(identifier, of: toolbar).image?.isValid == true, "\(identifier)")
        }
        let colors = try #require(item("colorBy", of: toolbar) as? NSToolbarItemGroup)
        #expect(colors.subitems.map(\.label) == ["Kind", "Compression"])
        #expect(colors.subitems.allSatisfy { $0.image?.isValid == true })
    }

    @Test func `the items show the feature's state`() throws {
        let reading = makeToolbar(makeStore())
        defer { reading.stop() }
        #expect(try !button("extract", of: reading).isEnabled)
        #expect(try !button("enclosingFolder", of: reading).isEnabled)
        #expect(try button("outline", of: reading).state == .off)

        let read = makeToolbar(makeStore {
            $0.phase = .read
            $0.selection = [3, 4]
            $0.zoom = 2
            $0.isOutlineVisible = true
            $0.colorBy = .compression
            $0.searchText = "photo"
        })
        defer { read.stop() }
        let extract = try button("extract", of: read)
        #expect(extract.isEnabled)
        #expect(try item("extract", of: read).toolTip == "Extract 2 Items, beside the archive")
        #expect(try item("extract", of: read).label == "Extract")
        #expect(try button("enclosingFolder", of: read).isEnabled)
        #expect(try button("outline", of: read).state == .on)
        #expect(try (item("colorBy", of: read) as? NSToolbarItemGroup)?.selectedIndex == 1)
        #expect(try (item("search", of: read) as? NSSearchToolbarItem)?.searchField.stringValue == "photo")
    }

    /// As a launch after the person moved and removed items finds it.
    @Test func `the person's arrangement is used`() {
        let identifier = UUID().uuidString, key = "NSToolbar Configuration \(identifier)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set([
            "TB Display Mode": 1, "TB Icon Size Mode": 1, "TB Is Shown": 1, "TB Size Mode": 1,
            "TB Default Item Identifiers": ["outline", "enclosingFolder", "NSToolbarFlexibleSpaceItem", "colorBy", "extract", "search"],
            "TB Item Identifiers": ["colorBy", "NSToolbarFlexibleSpaceItem", "outline"],
        ] as [String: Any], forKey: key)
        let toolbar = InspectorToolbar(store: makeStore(), identifier: identifier)
        defer { toolbar.stop() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = toolbar.toolbar
        #expect(toolbar.toolbar.items.map(\.itemIdentifier.rawValue) == ["colorBy", "NSToolbarFlexibleSpaceItem", "outline"])
        #expect(toolbar.toolbar.displayMode == .iconAndLabel)
    }

    @Test func `the items change the feature's state`() throws {
        let store = makeStore { $0.zoom = 2 }
        let toolbar = makeToolbar(store)
        defer { toolbar.stop() }
        try button("outline", of: toolbar).performClick(nil)
        #expect(store.isOutlineVisible)
        try button("enclosingFolder", of: toolbar).performClick(nil)
        #expect(store.zoom == nil)
        let colors = try #require(item("colorBy", of: toolbar) as? NSToolbarItemGroup)
        colors.selectedIndex = 1
        try NSApp.sendAction(#require(colors.action), to: colors.target, from: colors)
        #expect(store.colorBy == .compression)
        let field = try #require(item("search", of: toolbar) as? NSSearchToolbarItem).searchField
        field.stringValue = "photo"
        toolbar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(store.searchText == "photo")
        // Emptied by its button.
        field.stringValue = ""
        field.sendAction(field.action, to: field.target)
        #expect(store.searchText.isEmpty)
    }

    /// Find, when the person took the search field out of the toolbar and hid what's left.
    @Test func `Find brings the search field back`() async throws {
        let store = makeStore()
        let toolbar = makeToolbar(store)
        defer { toolbar.stop() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = toolbar.toolbar
        func searchFields() -> Int { toolbar.toolbar.items.count { $0.itemIdentifier.rawValue == "search" } }
        try toolbar.toolbar.removeItem(at: #require(toolbar.toolbar.items.firstIndex { $0.itemIdentifier.rawValue == "search" }))
        toolbar.toolbar.isVisible = false
        try #require(searchFields() == 0)
        // The toolbar has seen the store's first state once it follows a change; only what's asked after that is Find's.
        store.send(.showInOutlineTapped(3, folder: 2))
        let outline = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "outline" }?.view as? NSButton)
        while outline.state == .off { await Task.yield() }
        store.send(.findShortcutPressed)
        while searchFields() == 0 { await Task.yield() }
        #expect(toolbar.toolbar.isVisible)
        #expect(searchFields() == 1)
        // It has the keyboard, a few turns of the run loop later at most.
        let field = try #require(toolbar.toolbar.items.lazy.compactMap { $0 as? NSSearchToolbarItem }.first).searchField
        for _ in 0..<50 where field.currentEditor() == nil {
            await withCheckedContinuation { continuation in RunLoop.main.perform { continuation.resume() } }
        }
        #expect(field.currentEditor() != nil)
    }

    /// In a toolbar that's shown, the items follow the state as it changes.
    @Test func `the items follow the state`() async throws {
        let store = makeStore()
        let toolbar = makeToolbar(store)
        defer { toolbar.stop() }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 300), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = toolbar.toolbar
        let outline = try #require(toolbar.toolbar.items.first { $0.itemIdentifier.rawValue == "outline" }?.view as? NSButton)
        #expect(outline.state == .off)
        store.send(.showInOutlineTapped(3, folder: 2))
        // (The suite's time limit ends this if it never does.)
        while outline.state == .off { await Task.yield() }
    }
}
