import Synchronization

// A catalog walk's entries as they're recorded, taken by another thread (Unwrap/DESIGN.md, "The inspector: data,
// extraction, outline, search"): the inspector pulls them at frame rate; nothing is pushed per entry.

/// Rows of a catalog, published by a walk as it records them: a struct of arrays sharing the walk catalog's name arena
/// (one reference for the batch, no `ArchiveItem` per row until one is asked for).
///
/// Indices are the entries' positions in the whole catalog: a batch's first is the number of entries published before
/// it, and ``ArchiveItem/index`` of each item is its catalog index, so an item from a batch equals the finished
/// catalog's.
public struct CatalogBatch: Sendable, RandomAccessCollection {
    /// The rows, numbered from 0, in the walk catalog's arena.
    let rows: ArchiveCatalog
    /// The first row's position in the whole catalog.
    public let startIndex: Int

    init(rows: ArchiveCatalog, startIndex: Int) {
        self.rows = rows
        self.startIndex = startIndex
    }

    /// The entries `range` of `catalog`, as a feed would have published them (a tree built a batch at a time from a
    /// whole catalog: tests and benchmarks).
    package init(_ catalog: ArchiveCatalog, range: Range<Int>) {
        var rows = ArchiveCatalog(sharing: catalog.arena)
        rows.archiveID = catalog.archiveID
        rows.reserveCapacity(range.count)
        for index in range {
            rows.appendRow(of: catalog, at: index)
        }
        self.init(rows: rows, startIndex: range.lowerBound)
    }

    public var endIndex: Int { startIndex + rows.count }

    /// Entry `index`'s name (an index of the whole catalog).
    public func path(at index: Int) -> ArchivePath {
        rows.path(at: index - startIndex)
    }

    public subscript(index: Int) -> ArchiveItem {
        var item = rows[index - startIndex]
        item.index = index
        return item
    }
}

/// The entries a catalog walk records (``Archive/catalog(options:)`` with ``ContentOptions/feed``), taken in batches by
/// another thread: polled, never pushed. The walk publishes every 1,024 entries and, however it ends, the rest; then
/// ``end`` says how it ended.
///
/// A feed serves one walk. Batches share the walk catalog's name arena, which they keep alive: a batch stays valid
/// after the walk and its catalog are gone.
public final class CatalogFeed: Sendable {
    /// How the walk ended.
    public enum End: Sendable {
        /// Every entry was recorded (the catalog was returned).
        case completed
        /// The walk failed with the error the catalog call threw; the batches hold the entries before it.
        case failed(ArchiveError)
        /// The walk was cancelled.
        case cancelled
    }

    private struct State {
        var batches: [CatalogBatch] = []
        var entryCount = 0
        var expectedSize: Int?
        var end: End?
    }

    private let state = Mutex(State())

    public init() {}

    /// The batches published since the last call, in archive order (each batch's indices follow the one before).
    public func take() -> [CatalogBatch] {
        state.withLock { state in
            let batches = state.batches
            state.batches = []
            return batches
        }
    }

    /// Entries published so far (taken or not).
    public var entryCount: Int {
        state.withLock(\.entryCount)
    }

    /// How far the walk has read, 0…1, where something measures it: the published entries' share of
    /// ``expectedSize`` isn't one (sizes are entries', not the stream's), so `nil` until a format counts its stream.
    public var fractionRead: Double? {
        nil
    }

    /// The decoded total the walk reads, where the format states it without decoding: an `.aea`'s (its root header's
    /// raw size) and a plain `.aar`'s (its file size); `nil` for every other format.
    public var expectedSize: Int? {
        state.withLock(\.expectedSize)
    }

    /// How the walk ended; `nil` while it runs. Set after the last batch is published.
    public var end: End? {
        state.withLock(\.end)
    }

    func publish(_ batch: CatalogBatch) {
        state.withLock { state in
            state.entryCount += batch.count
            state.batches.append(batch)
        }
    }

    func setExpectedSize(_ size: Int?) {
        state.withLock { $0.expectedSize = size }
    }

    func finish(_ end: End) {
        state.withLock { $0.end = end }
    }
}

/// The walk's side of a feed: the rows appended since the last batch, published every ``batchSize`` (and by
/// ``flush()`` when the walk ends).
///
/// `@unchecked Sendable`: only the walk's catalog calls ``add(_:at:)``, in order from one task at a time, and
/// ``Archive/catalog(options:)`` calls ``flush()`` after the walk returned or threw.
final class CatalogFeeder: @unchecked Sendable {
    static let batchSize = 1024
    let feed: CatalogFeed
    let archiveID: UInt64
    private var pending: ArchiveCatalog?
    /// The pending rows' first catalog index.
    private var start = 0

    init(feed: CatalogFeed, archiveID: UInt64) {
        self.feed = feed
        self.archiveID = archiveID
    }

    /// Takes row `index` of the walk's `catalog`, just appended.
    func add(_ catalog: borrowing ArchiveCatalog, at index: Int) {
        if pending == nil {
            var rows = ArchiveCatalog(sharing: catalog.arena)
            rows.archiveID = archiveID
            rows.reserveCapacity(Self.batchSize)
            pending = rows
            start = index
        }
        pending!.appendRow(of: catalog, at: index)
        if pending!.count >= Self.batchSize { flush() }
    }

    /// Publishes the pending rows, if any.
    func flush() {
        guard let rows = pending else { return }
        pending = nil
        feed.publish(CatalogBatch(rows: rows, startIndex: start))
    }
}
