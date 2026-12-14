import Foundation
import Synchronization

/// Everything SwiftUI asked of the collection and the rows since the last report.
struct Accesses {
    var phase = "launch"
    var countReads = 0
    /// Positions passed to the collection's subscript, in call order.
    var elements: [Int] = []
    /// Elements whose `id` was read.
    var ids: [Int] = []
    /// Elements the row closure (the `List`/`ForEach` content closure) was called for.
    var rowsMade: [Int] = []
    /// Elements whose `Row.body` was evaluated.
    var bodies: [Int] = []

    var isEmpty: Bool {
        countReads == 0 && elements.isEmpty && ids.isEmpty && rowsMade.isEmpty && bodies.isEmpty
    }
}

/// Counts accesses and prints what changed whenever the main run loop is about to sleep, after SwiftUI's own update
/// (its observer runs at a lower order), so each line is one burst of work.
enum Probe {
    static let accesses = Mutex(Accesses())
    static let start = ContinuousClock.now

    static func record(_ update: (inout Accesses) -> Void) {
        accesses.withLock { update(&$0) }
    }

    static func install() {
        setvbuf(stdout, nil, _IOLBF, 0)
        _ = start
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            report()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// Reports what's pending under the current phase, then starts a new one.
    static func begin(_ phase: String) {
        report()
        record { $0.phase = phase }
    }

    static func report() {
        let taken = accesses.withLock { accesses in
            let taken = accesses
            accesses = Accesses(phase: accesses.phase)
            return taken
        }
        guard !taken.isEmpty else { return }
        let elapsed = (ContinuousClock.now - start).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2)))
        print("""
        [\(elapsed) \(taken.phase)] count reads \(taken.countReads) · elements \(summary(taken.elements)) · \
        ids \(summary(taken.ids)) · rows made \(summary(taken.rowsMade)) · bodies \(summary(taken.bodies))
        """)
    }

    /// "N", "N (D distinct)", plus the range of positions.
    static func summary(_ positions: [Int]) -> String {
        guard let low = positions.min(), let high = positions.max() else { return "0" }
        let distinct = Set(positions).count
        let calls = distinct == positions.count ? "\(distinct)" : "\(positions.count) (\(distinct) distinct)"
        return "\(calls) [\(low)…\(high)]"
    }
}

struct Item: Identifiable {
    let index: Int
    /// The collection's revision when this element was made: shown by the row, so edits must reach the screen.
    var revision = 0

    var id: Int {
        Probe.record { $0.ids.append(index) }
        return index
    }
}

/// Ids 0..<size, recording every subscript as an id read: the separate id collection for `LazyRows(ids:load:)`.
struct LoggingIDs: RandomAccessCollection {
    let size: Int

    var startIndex: Int { 0 }
    var endIndex: Int { size }

    subscript(position: Int) -> Int {
        Probe.record { $0.ids.append(position) }
        return position
    }
}

/// A collection that makes its elements on demand and records every count and subscript.
struct LoggingItems: RandomAccessCollection {
    var size: Int
    /// Changes the value without changing the contents, as a rebuilt array or a fresh `filter` result would.
    var version = 0
    /// Changes every element's contents.
    var revision = 0

    var startIndex: Int { 0 }
    var endIndex: Int { size }

    var count: Int {
        Probe.record { $0.countReads += 1 }
        return size
    }

    subscript(position: Int) -> Item {
        Probe.record { $0.elements.append(position) }
        return Item(index: position, revision: revision)
    }
}

/// The app's data, observed by `ContentView`'s body.
@Observable
final class Store {
    var items: LoggingItems
    /// State the body shows but the list doesn't use.
    var generation = 0

    init(size: Int) {
        items = LoggingItems(size: size)
    }
}
