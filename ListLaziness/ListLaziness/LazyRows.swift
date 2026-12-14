import SwiftUI

/// A collection of cheap row handles over any random-access collection, so `List`, `ForEach`, and `LazyVStack` load
/// only the elements of the rows they show.
///
/// ## Overview
///
/// `List` reads every element of its data, and every element's id, when it first appears and again whenever the data's
/// value changes (macOS reads each twice); only the rows on screen evaluate their bodies. `ForEach` inside a `List`, a
/// key-path id, and static sibling rows all behave the same. When elements are expensive to produce (decoded, computed,
/// fetched), that eager walk is the cost.
///
/// `LazyRows` hands `List` elements that are cheap to read instead: each ``LazyRow`` carries its id and position, and
/// produces the base element only when its ``LazyRow/value`` is read, which ``Deferred`` does in the row's `body`. Over
/// 10,000 computed elements, loads fell from 10,000 to the visible rows (23 on macOS, 15 on iOS) at launch and after
/// every change, in `List`, `ForEach`, and `LazyVStack` alike (`RESULTS.md`).
///
/// It pays when the base computes its elements: a lazy `map`, a decoder, a collection backed by a database or a file.
/// An `Array` already in memory is cheap to read, so wrapping one gains little.
///
/// ## Usage
///
/// Wrap the data and make each row a ``Deferred`` with the row view's initializer:
///
/// ```swift
/// // Identified by position: data that only grows at the end.
/// List(LazyRows(records.lazy.map(Record.init(decoding:)))) { Deferred($0, content: RecordRow.init) }
///
/// // Identified by a parallel collection of ids with the same indices.
/// List(LazyRows(records.lazy.map(Record.init(decoding:)), ids: recordIDs)) { Deferred($0, content: RecordRow.init) }
///
/// // Ids first, each element loaded when its row is shown.
/// List(LazyRows(ids: recordIDs, load: database.record(for:))) { Deferred($0, content: RecordRow.init) }
///
/// // The same rows through ForEach, in a List or a lazy stack.
/// ScrollView {
///     LazyVStack { ForEach(LazyRows(ids: recordIDs, load: database.record(for:))) { Deferred($0, content: RecordRow.init) } }
/// }
/// ```
///
/// With an `@Observable` model, build the rows in `body` from the model's properties:
///
/// ```swift
/// @Observable final class Library {
///     var recordIDs: [Record.ID] = []
/// }
///
/// struct RecordsView: View {
///     let library: Library
///     let database: Database
///
///     var body: some View {
///         List(LazyRows(ids: library.recordIDs, load: database.record(for:))) { Deferred($0, content: RecordRow.init) }
///     }
/// }
/// ```
///
/// ## Best practices
///
/// - **Read the element in `body`, never in the row closure.** macOS's `List` calls the row closure for every row
///   `scrollTo` passes (4,900 to reach row 5,000) and for about 300 rows at launch, but evaluates only visible rows'
///   bodies. ``Deferred`` reads ``LazyRow/value`` in its `body`; a custom row view takes the ``LazyRow`` and does the
///   same.
/// - **Keep ids cheap.** `List` still walks every handle and reads every id whenever the data's value changes: use stored
///   ids, positions, or a plain id array, never ids computed from the elements.
/// - **Pass inputs that compare equal when nothing changed.** SwiftUI skips the walk, and rows skip reloading, when the
///   new value compares equal to the old one. Equal values do; closures do when what they capture does: a captured
///   plain value (an `Int`) and the same object compared equal on both platforms, while a closure capturing an object
///   made in `body` (a formatter, a fresh model) is unequal on every update, and each visible row reloads whenever
///   it's re-made. Captured values with heap storage (`String`, `Array`) weren't measured.
/// - **Pass row content as a function reference** (`RecordRow.init`), or as a closure that captures only plain values
///   and long-lived objects.
/// - **Give `List` the row closure directly.** A generic helper that forwards a row closure wraps it in another
///   closure, and `List(data) { … }` then walks every handle on each update of its parent, even an unrelated one;
///   `List { ForEach(data) { … } }` with the same closure read nothing. In helpers, prefer `ForEach`.
/// - **Choose identity deliberately.** ``init(_:)`` identifies rows by position, which suits data that grows at the end.
///   When rows are inserted, removed, or moved, pass real ids (``init(_:ids:)`` or ``init(ids:load:)``), or SwiftUI keeps
///   row state and animates by position.
/// - **Cache in the loader if loading is expensive.** Nothing here caches: ``LazyRow/value`` reads the base every time,
///   so `load` runs whenever a row's body does (when it's shown, and when its row changes).
///
/// ## Value semantics and Observation
///
/// Rows and handles are values: each holds a copy of the base and ids (for an `Array`, a reference to its shared
/// buffer), so a handle keeps the element it was made from, and rows made after a mutation see the new data. Both are
/// `Sendable` when the base and ids are. ``init(ids:load:)`` is a value only as far as `load` is: a loader that reads a
/// reference sees that reference's current state.
///
/// Built in `body` from a model's property, the rows make the body track that property, so a change re-renders the list
/// with new handles. Reading a handle's ``LazyRow/value`` tracks nothing of the model, because it reads the handle's own
/// copy. When the elements are `@Observable` objects, a row that reads an element's property tracks that element only:
/// editing one element updates its row without touching the collection. `./run.sh --checks` checks all of this.
///
/// ## Complexity
///
/// Subscripting and index movement forward to the base and the ids: O(1) when theirs are. Making a handle never reads
/// the base element.
struct LazyRows<Base: RandomAccessCollection, IDs: RandomAccessCollection>: RandomAccessCollection
    where IDs.Element: Hashable, IDs.Index == Base.Index {
    typealias Index = Base.Index
    typealias Indices = Base.Indices
    typealias Element = LazyRow<Base, IDs.Element>

    /// The collection whose elements the rows load: read only through ``LazyRow/value``.
    let base: Base
    /// Each row's id, at the same index as its element in ``base``.
    let ids: IDs

    /// Rows over a collection, identified by a parallel collection of ids.
    ///
    /// ```swift
    /// List(LazyRows(decodedRecords, ids: recordIDs)) { Deferred($0, content: RecordRow.init) }
    /// ```
    ///
    /// - Parameters:
    ///   - base: The elements, read only when a row's body reads its handle's ``LazyRow/value``.
    ///   - ids: The rows' ids, cheap to read: `List` reads all of them whenever the rows' value changes.
    /// - Precondition: `ids` has the same start and end indices as `base`.
    init(_ base: Base, ids: IDs) {
        precondition(ids.startIndex == base.startIndex && ids.endIndex == base.endIndex, "ids must share the base's indices")
        self.base = base
        self.ids = ids
    }

    var startIndex: Index { base.startIndex }
    var endIndex: Index { base.endIndex }
    var indices: Indices { base.indices }

    func index(after position: Index) -> Index { base.index(after: position) }
    func index(before position: Index) -> Index { base.index(before: position) }
    func index(_ position: Index, offsetBy distance: Int) -> Index { base.index(position, offsetBy: distance) }

    func index(_ position: Index, offsetBy distance: Int, limitedBy limit: Index) -> Index? {
        base.index(position, offsetBy: distance, limitedBy: limit)
    }

    func distance(from start: Index, to end: Index) -> Int { base.distance(from: start, to: end) }

    /// The handle at `position`: reads its id, never the base element.
    subscript(position: Index) -> Element {
        LazyRow(id: ids[position], base: base, position: position)
    }
}

extension LazyRows where IDs == Base.Indices {
    /// Rows over a collection, identified by their positions in it.
    ///
    /// ```swift
    /// List(LazyRows(records.lazy.map(Record.init(decoding:)))) { Deferred($0, content: RecordRow.init) }
    /// ```
    ///
    /// Positions suit data that only grows at the end. An insertion or removal shifts every later row's identity, so
    /// SwiftUI animates and keeps row state by position; use ``init(_:ids:)`` when rows move.
    ///
    /// - Parameter base: The elements, read only when a row's body reads its handle's ``LazyRow/value``.
    init(_ base: Base) {
        self.init(base, ids: base.indices)
    }
}

extension LazyRows {
    /// Rows identified by `ids`, each element loaded by `load` when its row's body reads it.
    ///
    /// ```swift
    /// List(LazyRows(ids: library.recordIDs, load: database.record(for:))) { Deferred($0, content: RecordRow.init) }
    /// ```
    ///
    /// `load` runs every time a row's body reads its value: when the row is shown, and again when the row changes.
    /// Nothing caches the result; cache in `load` if loading is expensive. Pass a function or a method of a long-lived
    /// object, or a closure capturing only plain values and long-lived objects: one that captures an object made in
    /// `body` compares unequal on every update, and `List` then reads every id again and visible rows reload.
    ///
    /// - Parameters:
    ///   - ids: The rows' ids, cheap to read: `List` reads all of them whenever the rows' value changes.
    ///   - load: Produces the element for an id. The rows are values only as far as `load` is: a loader that reads a
    ///     reference sees that reference's current state.
    init<Item>(ids: IDs, load: @escaping (IDs.Element) -> Item) where Base == LazyMapCollection<IDs, Item> {
        self.init(ids.lazy.map(load), ids: ids)
    }
}

extension LazyRows: Sendable where Base: Sendable, IDs: Sendable {}

/// One row of ``LazyRows``: its id and position, and its element on demand.
///
/// Read ``value`` in a row view's `body`, which SwiftUI evaluates only for rows on screen, not in the closure that makes
/// the row. ``Deferred`` does this for any row view; a row view of your own can take the handle instead:
///
/// ```swift
/// struct RecordCell<Base: Collection>: View where Base.Element == Record {
///     let row: LazyRow<Base, Record.ID>
///
///     var body: some View {
///         let record = row.value
///         Text(record.title)
///     }
/// }
/// ```
///
/// A handle is a value holding a copy of its base: it keeps the element it was made from after the original collection
/// changes, and reading ``value`` tracks nothing of an `@Observable` model the base came from.
struct LazyRow<Base: Collection, ID: Hashable>: Identifiable {
    /// The row's identity in `List` and `ForEach`.
    let id: ID
    /// The handle's copy of the rows' base collection.
    let base: Base
    /// The element's index in ``base``.
    let position: Base.Index

    /// The row's element, read from the base on every access.
    ///
    /// - Complexity: The base's subscript; for ``LazyRows/init(ids:load:)``, one call to `load`.
    var value: Base.Element { base[position] }
}

extension LazyRow: Sendable where Base: Sendable, ID: Sendable, Base.Index: Sendable {}

/// A row view that reads its ``LazyRow``'s element in `body`, so only rows SwiftUI shows load their elements.
///
/// ```swift
/// List(LazyRows(ids: recordIDs, load: database.record(for:))) { Deferred($0, content: RecordRow.init) }
///
/// // With other inputs: capture plain values and long-lived objects, not objects made in body.
/// List(rows) { row in Deferred(row) { RecordRow(record: $0, style: style) } }
/// ```
///
/// SwiftUI compares a re-made row with the previous one and skips its body when they're equal. A function reference
/// compares equal; so did closures capturing a plain value (an `Int`) or the same object on every update. A closure
/// capturing a new object on every update makes the row unequal, so its body runs and reloads the element whenever the
/// row is re-made (measured on macOS and iOS; captured `String`s and arrays weren't).
struct Deferred<Base: Collection, ID: Hashable, Content: View>: View {
    let row: LazyRow<Base, ID>
    let content: (Base.Element) -> Content

    /// A row that shows `content` for the handle's element, read when SwiftUI evaluates the row's body.
    ///
    /// - Parameters:
    ///   - row: The handle from ``LazyRows``.
    ///   - content: The row's view for the element: a row view's initializer, or a closure capturing only plain values
    ///     and long-lived objects.
    init(_ row: LazyRow<Base, ID>, @ViewBuilder content: @escaping (Base.Element) -> Content) {
        self.row = row
        self.content = content
    }

    var body: some View {
        content(row.value)
    }
}
