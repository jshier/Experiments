import SwiftUI

/// How the collection reaches the list. Choose with `-Mode NAME` (and `-Lazy NAME` for what it wraps, `-CapturingRow
/// YES` for row closures that capture); `-Count N` sets the size (10,000), `-Interactive YES` skips the scripted steps
/// and keeps the app open to scroll by hand.
enum Mode: String, CaseIterable {
    /// `List(items) { Row }`
    case list
    /// `List { ForEach(items) { Row } }`
    case forEach
    /// `List { ForEach(items, id: \.index) { Row } }`: ids from a stored property, never `Item.id`
    case forEachKeyPath
    /// `List { Text; ForEach(items) { Row } }`: a static row beside the `ForEach`
    case forEachMixed
    /// `ScrollView { LazyVStack { ForEach(items) { Row } } }`, for comparison
    case lazyVStack
}

/// What the list gets as its data. Choose with `-Lazy NAME`.
enum Lazy: String {
    /// The `LoggingItems` themselves.
    case none
    /// `LazyRows(items)`: handles identified by position.
    case indices
    /// `LazyRows(ids: LoggingIDs) { items[$0] }`: handles from a separate id collection, loaded by a closure.
    case ids
}

@main
struct ListLazinessApp: App {
    let mode: Mode
    let lazy: Lazy
    let capturingRow: Bool
    let store: Store
    let interactive: Bool

    init() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "Checks") {
            exit(LazyRowsChecks.run() ? 0 : 1)
        }
        mode = defaults.string(forKey: "Mode").flatMap(Mode.init(rawValue:)) ?? .list
        lazy = defaults.string(forKey: "Lazy").flatMap(Lazy.init(rawValue:)) ?? .none
        capturingRow = defaults.bool(forKey: "CapturingRow")
        let count = defaults.integer(forKey: "Count")
        store = Store(size: count > 0 ? count : 10000)
        interactive = defaults.bool(forKey: "Interactive")
        let capturing = capturingRow ? ", capturing row closure" : ""
        print("mode \(mode.rawValue), lazy \(lazy.rawValue)\(capturing), \(store.items.size) items")
        Probe.install()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(mode: mode, lazy: lazy, capturingRow: capturingRow, store: store, interactive: interactive)
        }
        #if os(macOS)
        .defaultSize(width: 400, height: 600)
        #endif
    }
}

struct Row: View {
    let item: Item

    var body: some View {
        let _ = Probe.record { $0.bodies.append(item.index) }
        Text("Row \(item.index), revision \(item.revision)")
    }
}

struct ContentView: View {
    let mode: Mode
    let lazy: Lazy
    let capturingRow: Bool
    let store: Store
    let interactive: Bool

    var body: some View {
        let items = store.items
        let size = items.size
        ScrollViewReader { proxy in
            VStack(alignment: .leading) {
                Text("\(mode.rawValue), \(size) items, update \(store.generation)").padding(.horizontal)
                switch (lazy, capturingRow) {
                case (.none, false):
                    itemRows(items)
                case (.indices, false):
                    positionRows(LazyRows(items))
                case (.ids, false):
                    idRows(LazyRows(ids: LoggingIDs(size: size)) { items[$0] })
                case (.none, true):
                    rows(items, keyPath: \.index, row: Self.row)
                case (.indices, true):
                    rows(LazyRows(items), keyPath: \.id, row: Self.lazyRow)
                case (.ids, true):
                    rows(LazyRows(ids: LoggingIDs(size: size)) { items[$0] }, keyPath: \.id, row: Self.lazyRow)
                }
            }
            .task {
                guard !interactive else { return }
                await drive(proxy)
            }
        }
    }

    // One builder per data type, so each row closure captures nothing and compares equal across updates.

    @ViewBuilder
    func itemRows(_ data: LoggingItems) -> some View {
        switch mode {
        case .list: List(data) { Self.row($0) }
        case .forEach: List { ForEach(data) { Self.row($0) } }
        case .forEachKeyPath: List { ForEach(data, id: \.index) { Self.row($0) } }
        case .forEachMixed: List { Text("Static row"); ForEach(data) { Self.row($0) } }
        case .lazyVStack: ScrollView { LazyVStack(alignment: .leading) { ForEach(data) { Self.row($0) } }.padding(.horizontal) }
        }
    }

    @ViewBuilder
    func positionRows(_ data: LazyRows<LoggingItems, Range<Int>>) -> some View {
        switch mode {
        case .list: List(data) { Self.lazyRow($0) }
        case .forEach: List { ForEach(data) { Self.lazyRow($0) } }
        case .forEachKeyPath: List { ForEach(data, id: \.id) { Self.lazyRow($0) } }
        case .forEachMixed: List { Text("Static row"); ForEach(data) { Self.lazyRow($0) } }
        case .lazyVStack: ScrollView { LazyVStack(alignment: .leading) { ForEach(data) { Self.lazyRow($0) } }.padding(.horizontal) }
        }
    }

    @ViewBuilder
    func idRows(_ data: LazyRows<LazyMapCollection<LoggingIDs, Item>, LoggingIDs>) -> some View {
        switch mode {
        case .list: List(data) { Self.lazyRow($0) }
        case .forEach: List { ForEach(data) { Self.lazyRow($0) } }
        case .forEachKeyPath: List { ForEach(data, id: \.id) { Self.lazyRow($0) } }
        case .forEachMixed: List { Text("Static row"); ForEach(data) { Self.lazyRow($0) } }
        case .lazyVStack: ScrollView { LazyVStack(alignment: .leading) { ForEach(data) { Self.lazyRow($0) } }.padding(.horizontal) }
        }
    }

    /// One generic builder for every data type: its row closures capture `row`, so they're new values on every update.
    @ViewBuilder
    func rows<Data: RandomAccessCollection, RowView: View>(
        _ data: Data,
        keyPath: KeyPath<Data.Element, Int>,
        row: @escaping (Data.Element) -> RowView
    ) -> some View where Data.Element: Identifiable {
        switch mode {
        case .list:
            List(data) { row($0) }
        case .forEach:
            List { ForEach(data) { row($0) } }
        case .forEachKeyPath:
            List { ForEach(data, id: keyPath) { row($0) } }
        case .forEachMixed:
            List {
                Text("Static row")
                ForEach(data) { row($0) }
            }
        case .lazyVStack:
            ScrollView {
                LazyVStack(alignment: .leading) { ForEach(data) { row($0) } }.padding(.horizontal)
            }
        }
    }

    /// The row closure: counted separately from the row's body.
    static func row(_ item: Item) -> Row {
        Probe.record { $0.rowsMade.append(item.index) }
        return Row(item: item)
    }

    /// The row closure for `LazyRows`: makes a row that reads its item only in its body.
    static func lazyRow<Base>(_ row: LazyRow<Base, Int>) -> Deferred<Base, Int, Row> where Base.Element == Item {
        Probe.record { $0.rowsMade.append(row.id) }
        return Deferred(row, content: Row.init(item:))
    }

    /// Scripted steps, a second apart so each one's work settles before the next.
    func drive(_ proxy: ScrollViewProxy) async {
        let steps: [(String, () -> Void)] = [
            ("update unrelated state", { store.generation += 1 }),
            ("same items, new collection value", { store.items.version += 1 }),
            ("edit every item's contents", { store.items.revision += 1 }),
            ("append one item", { store.items.size += 1 }),
            ("scroll to middle", { proxy.scrollTo(store.items.size / 2, anchor: .top) }),
            ("scroll to end", { proxy.scrollTo(store.items.size - 1, anchor: .bottom) }),
        ]
        for (phase, action) in steps {
            try? await Task.sleep(for: .seconds(1))
            Probe.begin(phase)
            action()
        }
        try? await Task.sleep(for: .seconds(1))
        Probe.begin("done")
        exit(0)
    }
}
