import AppKit
import ComposableArchitecture
import Observation
import SwiftUI

/// An inspector window's toolbar: AppKit's own, which the person can rearrange (View › Customize Toolbar…, or its context menu)
/// and show as icons, icons and text, or text. AppKit remembers that, for every inspector's window.
///
/// Not SwiftUI's `toolbar(id:)`: beside a `NavigationSplitView`, or with `searchable`, it forgets the items' arrangement in the
/// next window (measured, macOS 27.3: the display mode stays, moved and removed items come back). So the hosting view
/// bridges none of its own (``HostedWindow``).
@MainActor
public final class InspectorToolbar: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {
    public let toolbar: NSToolbar
    private let store: StoreOf<Inspector>
    private var updates: Task<Void, Never>?

    /// - Parameter identifier: What AppKit saves the person's arrangement under; windows with the same one share it. (Tests have
    ///   their own, so that they don't change the person's: `-InspectorToolbar NAME` at launch.)
    public init(store: StoreOf<Inspector>, identifier: String = UserDefaults.standard.string(forKey: "InspectorToolbar") ?? "Inspector") {
        self.store = store
        toolbar = NSToolbar(identifier: identifier)
        super.init()
        toolbar.delegate = self
        // Until the person chooses another.
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        updates = Task { [weak self, store] in
            var focusRequest = store.searchFocusRequest
            for await state in Observations({ Shown(store) }) {
                guard let self else { return }
                for item in toolbar.items { update(item, to: state) }
                if state.searchFocusRequest != focusRequest {
                    focusRequest = state.searchFocusRequest
                    focusSearch()
                }
            }
        }
    }

    /// The window closes.
    public func stop() {
        updates?.cancel()
    }

    // MARK: Items

    /// What the items show of the feature's state.
    private struct Shown {
        var canExtract: Bool
        var canShowEnclosingFolder: Bool
        var colorBy: Inspector.ColorBy
        var extractTitle: String
        var isOutlineVisible: Bool
        var searchFocusRequest: Int
        var searchText: String

        @MainActor
        init(_ store: StoreOf<Inspector>) {
            canExtract = store.canExtract
            canShowEnclosingFolder = store.canShowEnclosingFolder
            colorBy = store.colorBy
            extractTitle = String(localized: store.extractTitle)
            isOutlineVisible = store.isOutlineVisible
            searchFocusRequest = store.searchFocusRequest
            searchText = store.searchText
        }
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.outline, .enclosingFolder, .flexibleSpace, .colorBy, .extract, .search]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.outline, .enclosingFolder, .colorBy, .extract, .search, .space, .flexibleSpace]
    }

    /// - Parameter isInserted: For the toolbar; else for the customization sheet, whose items only show what there is.
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar isInserted: Bool) -> NSToolbarItem? {
        let item: NSToolbarItem
        switch identifier {
        case .outline:
            item = button(identifier, .inspectorOutline, symbol: InspectorSymbol.outline, action: #selector(toggleOutline), type: .pushOnPushOff)
            item.isNavigational = true
            item.toolTip = String(localized: .inspectorOutlineHelp)
            item.view?.setAccessibilityIdentifier(isInserted ? AccessibilityID.Inspector.outlineToggle : nil)
        case .enclosingFolder:
            item = button(identifier, .inspectorEnclosingFolder, symbol: InspectorSymbol.enclosingFolder, action: #selector(showEnclosingFolder))
            item.isNavigational = true
            item.toolTip = String(localized: .inspectorEnclosingFolderHelp)
            item.view?.setAccessibilityIdentifier(isInserted ? AccessibilityID.Inspector.enclosingFolder : nil)
        case .colorBy:
            let choices: [(LocalizedStringResource, String)] = [
                (.inspectorColorByKind, InspectorSymbol.kind), (.inspectorColorByCompression, InspectorSymbol.compression),
            ]
            let names = choices.map { String(localized: $0.0) }
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier, images: zip(choices, names).map { Self.image($0.1, named: $1) }, selectionMode: .selectOne,
                labels: names, target: self, action: #selector(chooseColors)
            )
            group.label = String(localized: .inspectorColorBy)
            group.paletteLabel = group.label
            group.autovalidates = false
            group.toolTip = String(localized: .inspectorColorByHelp)
            for (choice, name) in zip(group.subitems, names) { choice.toolTip = name }
            group.setSelected(true, at: 0)
            item = group
        case .extract:
            // The same label whatever is selected, so that the toolbar stays still: the help tag, which VoiceOver reads too, and
            // the File menu's command say what it extracts. (VoiceOver's label is always the item's: a view's own is ignored.)
            item = button(identifier, .extract, symbol: InspectorSymbol.extract, action: #selector(extract))
            item.view?.setAccessibilityIdentifier(isInserted ? AccessibilityID.Inspector.extract : nil)
        case .search:
            let search = NSSearchToolbarItem(itemIdentifier: identifier)
            search.searchField.placeholderString = String(localized: .inspectorSearchPrompt)
            search.searchField.delegate = self
            search.searchField.target = self
            search.searchField.action = #selector(searchFieldChanged)
            search.searchField.sendsSearchStringImmediately = true
            item = search
        default:
            return nil
        }
        if isInserted { update(item, to: Shown(store)) }
        return item
    }

    private func button(
        _ identifier: NSToolbarItem.Identifier, _ title: LocalizedStringResource, symbol: String, action: Selector,
        type: NSButton.ButtonType = .momentaryPushIn
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = String(localized: title)
        item.paletteLabel = item.label
        // Enabled as the store says, when it says so.
        item.autovalidates = false
        let button = NSButton(image: Self.image(symbol, named: item.label), target: self, action: action)
        button.bezelStyle = .toolbar
        button.setButtonType(type)
        item.view = button
        // As text, and in the menu of what doesn't fit.
        let menuItem = NSMenuItem(title: item.label, action: action, keyEquivalent: "")
        menuItem.target = self
        item.menuFormRepresentation = menuItem
        return item
    }

    private static func image(_ symbol: String, named name: String) -> NSImage {
        NSImage(systemSymbolName: symbol, accessibilityDescription: name) ?? NSImage()
    }

    private func update(_ item: NSToolbarItem, to state: Shown) {
        switch item.itemIdentifier {
        case .outline:
            (item.view as? NSButton)?.state = state.isOutlineVisible ? .on : .off
            item.menuFormRepresentation?.state = state.isOutlineVisible ? .on : .off
        case .enclosingFolder:
            setEnabled(item, state.canShowEnclosingFolder)
        case .colorBy:
            (item as? NSToolbarItemGroup)?.selectedIndex = Inspector.ColorBy.allCases.firstIndex(of: state.colorBy) ?? 0
        case .extract:
            setEnabled(item, state.canExtract)
            item.toolTip = String(localized: state.canExtract ? .inspectorExtractHelp(title: state.extractTitle) : .inspectorExtractUnavailableHelp)
        case .search:
            guard let field = (item as? NSSearchToolbarItem)?.searchField, field.stringValue != state.searchText else { return }
            field.stringValue = state.searchText
        default:
            break
        }
    }

    private func setEnabled(_ item: NSToolbarItem, _ isEnabled: Bool) {
        item.isEnabled = isEnabled
        (item.view as? NSButton)?.isEnabled = isEnabled
        item.menuFormRepresentation?.isEnabled = isEnabled
    }

    // MARK: Actions

    @objc private func toggleOutline() {
        @Bindable var store = store
        $store.isOutlineVisible.wrappedValue.toggle()
    }

    @objc private func showEnclosingFolder() {
        store.send(.enclosingFolderButtonTapped)
    }

    @objc private func chooseColors(_ group: NSToolbarItemGroup) {
        guard Inspector.ColorBy.allCases.indices.contains(group.selectedIndex) else { return }
        @Bindable var store = store
        $store.colorBy.wrappedValue = Inspector.ColorBy.allCases[group.selectedIndex]
    }

    @objc private func extract() {
        store.send(.extractButtonTapped)
    }

    // MARK: Search

    /// Typed, or emptied (its button, Escape).
    @objc private func searchFieldChanged(_ field: NSSearchField) {
        search(for: field.stringValue)
    }

    public func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField else { return }
        search(for: field.stringValue)
    }

    private func search(for text: String) {
        guard store.searchText != text else { return }
        @Bindable var store = store
        $store.searchText.wrappedValue = text
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline) else { return false }
        search(for: textView.string)
        store.send(.searchSubmitted)
        return true
    }

    /// Edit › Find: the keyboard goes to the search field, which comes back if the person took it out of the toolbar, or hid that.
    private func focusSearch() {
        toolbar.isVisible = true
        if !toolbar.items.contains(where: { $0.itemIdentifier == .search }) {
            toolbar.insertItem(withItemIdentifier: .search, at: toolbar.items.count)
            // A field just put back isn't in the window before the next layout, and can't take the keyboard until then.
            NSApp.windows.first { $0.toolbar === toolbar }?.layoutIfNeeded()
        }
        (toolbar.items.first { $0.itemIdentifier == .search } as? NSSearchToolbarItem)?.beginSearchInteraction()
    }
}

private extension NSToolbarItem.Identifier {
    // Saved with the person's arrangement: renaming one would lose its place.
    static let colorBy = Self("colorBy")
    static let enclosingFolder = Self("enclosingFolder")
    static let extract = Self("extract")
    static let outline = Self("outline")
    static let search = Self("search")
}
