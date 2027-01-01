import ComposableArchitecture
import Observation
import SwiftUI

/// The inspector whose window is the app's main one: what the menu bar's inspector commands act on. (The main window, not
/// the key one: the Quick Look panel takes the keyboard from it, not its place.)
///
/// The windows are AppKit's (``HostedWindow``), so they say so themselves: a scene's focused values are for SwiftUI's.
@MainActor
@Observable
final class MainInspector {
    private(set) var store: StoreOf<Inspector>?
    @ObservationIgnored private var id: UUID?

    /// The window of `inspector` became the main one, or stopped being it. The next window may say so before the last one does.
    func windowChanged(isMain: Bool, id: UUID, store inspector: StoreOf<Inspector>) {
        if isMain {
            self.id = id
            store = inspector
        } else if self.id == id {
            self.id = nil
            store = nil
        }
    }
}

/// The inspector's commands in the menu bar. They have the keyboard shortcuts, not the toolbar's buttons: the person can take
/// any of those out of the toolbar, and a button that isn't there has no shortcut.
struct InspectorCommands: Commands {
    let main: MainInspector

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            ExtractCommand(main: main)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            FindCommand(main: main)
        }
        // View › Show Toolbar and Customize Toolbar….
        ToolbarCommands()
        CommandGroup(before: .toolbar) {
            InspectorViewCommands(main: main)
            Divider()
        }
    }
}

private struct ExtractCommand: View {
    let main: MainInspector

    var body: some View {
        Button(main.store?.extractTitle ?? .inspectorExtractAll, systemImage: InspectorSymbol.extract) {
            main.store?.send(.extractButtonTapped)
        }
        .keyboardShortcut("e")
        .disabled(main.store?.canExtract != true)
    }
}

/// Edit › Find: the toolbar's search field.
private struct FindCommand: View {
    let main: MainInspector

    var body: some View {
        Button(.inspectorFind, systemImage: InspectorSymbol.find) {
            main.store?.send(.findShortcutPressed)
        }
        .keyboardShortcut("f")
        .disabled(main.store == nil)
    }
}

private struct InspectorViewCommands: View {
    let main: MainInspector

    var body: some View {
        if let store = main.store {
            Items(store: store)
        } else {
            // No inspector in front: the same commands, which can't do anything.
            Group {
                Button(.inspectorShowOutline, systemImage: InspectorSymbol.outline) {}
                    .keyboardShortcut("l")
                Button(.inspectorEnclosingFolder, systemImage: InspectorSymbol.enclosingFolder) {}
                    .keyboardShortcut(.upArrow)
                Menu(.inspectorColorBy, systemImage: InspectorSymbol.colorBy) {}
            }
            .disabled(true)
        }
    }

    private struct Items: View {
        @Bindable var store: StoreOf<Inspector>

        var body: some View {
            Button(store.isOutlineVisible ? .inspectorHideOutline : .inspectorShowOutline, systemImage: InspectorSymbol.outline) {
                $store.isOutlineVisible.wrappedValue.toggle()
            }
            .keyboardShortcut("l")
            Button(.inspectorEnclosingFolder, systemImage: InspectorSymbol.enclosingFolder) {
                store.send(.enclosingFolderButtonTapped)
            }
            .keyboardShortcut(.upArrow)
            .disabled(!store.canShowEnclosingFolder)
            Picker(.inspectorColorBy, systemImage: InspectorSymbol.colorBy, selection: $store.colorBy) {
                InspectorColorChoices()
            }
            .pickerStyle(.menu)
        }
    }
}

/// What the map's colors can show: the toolbar's and the menu's choices.
struct InspectorColorChoices: View {
    var body: some View {
        Label(.inspectorColorByKind, systemImage: InspectorSymbol.kind).tag(Inspector.ColorBy.type)
        Label(.inspectorColorByCompression, systemImage: InspectorSymbol.compression).tag(Inspector.ColorBy.compression)
    }
}

/// The SF Symbols of the inspector's commands, the same in the toolbar and in the menus.
enum InspectorSymbol {
    static let colorBy = "paintpalette"
    static let compression = "arrow.down.right.and.arrow.up.left"
    static let enclosingFolder = "chevron.up"
    /// The launch window's, for expanding.
    static let extract = "arrow.up.bin"
    static let find = "magnifyingglass"
    static let kind = "square.on.circle"
    static let outline = "sidebar.leading"
}

extension Inspector.State {
    /// There's somewhere to go back out to: a folder is shown, or the map is magnified.
    var canShowEnclosingFolder: Bool { zoom != nil || isMapMagnified }

    /// What Extract extracts now.
    var extractTitle: LocalizedStringResource {
        switch selection.count {
        case 0: .inspectorExtractAll
        case 1: .inspectorExtractItem
        case let count: .inspectorExtractItems(count: count)
        }
    }
}
