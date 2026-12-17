/// What every source produces: `compactMap(\.property)` keeps the items whose `property` isn't `nil`.
public struct Item: Sendable, Equatable {
    public var property: Int?

    public init(property: Int?) {
        self.property = property
    }
}

/// The items a source produces, by position.
public enum Elements: String, Sendable, CaseIterable {
    /// `nil`, `nil`, then each position's own number: 2, 3, 4, …, so a value shows which element it came from.
    case matchAtThird
    /// Only `nil`s.
    case noMatch

    /// How many items a source that ends produces before it does.
    public static let finiteCount = 5

    public func item(at index: Int) -> Item {
        switch self {
        case .matchAtThird: Item(property: index < 2 ? nil : index)
        case .noMatch: Item(property: nil)
        }
    }
}

/// What a source does after its first `Elements.finiteCount` items.
public enum Tail: String, Sendable, CaseIterable {
    /// Ends.
    case finishes
    /// Produces nothing more and never ends (until its consumer's task is cancelled).
    case neverFinishes
    /// Keeps producing items forever.
    case endless
}

/// A source's script: its items, then its tail.
struct Script: Sendable {
    let elements: Elements
    let tail: Tail

    /// The item at `index`, or what the tail does there: `nil` once finished, after waiting forever if it never
    /// finishes.
    func element(at index: Int) async -> Item? {
        if tail != .endless, index >= Elements.finiteCount {
            if tail == .neverFinishes { await suspendUntilCancelled() }
            return nil
        }
        return elements.item(at: index)
    }

    /// The items a source that ends produces.
    var finiteItems: [Item] {
        (0..<Elements.finiteCount).map(elements.item(at:))
    }
}

/// Waits until the current task is cancelled: an `AsyncStream` nobody finishes ends its `next()` with `nil` then.
func suspendUntilCancelled() async {
    let (stream, continuation) = AsyncStream.makeStream(of: Never.self)
    for await _ in stream {}
    withExtendedLifetime(continuation) {}
}
