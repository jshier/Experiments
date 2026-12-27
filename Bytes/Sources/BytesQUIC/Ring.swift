internal import Bytes

/// A queue in a ring of values: appended at one end, removed at both, reached by position from the front. It grows to the
/// most it ever held and then allocates nothing more.
package struct Ring<Element: BitwiseCopyable>: ~Copyable {
    /// (Not an array: each element appended would check whether it's shared.)
    private var elements = UniqueArray<Element>()
    private var head = 0
    package private(set) var count = 0
    private let filler: Element

    /// - Parameter filler: What free places hold.
    package init(filler: Element) { self.filler = filler }

    package var isEmpty: Bool { count == 0 }
    package var first: Element? { count == 0 ? nil : self[0] }

    package subscript(position: Int) -> Element {
        @inline(__always) get {
            precondition(position >= 0 && position < count, "A position outside the ring")
            return elements[(head &+ position) & (elements.count &- 1)]
        }
        @inline(__always) set {
            precondition(position >= 0 && position < count, "A position outside the ring")
            elements[(head &+ position) & (elements.count &- 1)] = newValue
        }
    }

    package mutating func append(_ element: Element) {
        if count == elements.count { grow() }
        elements[(head &+ count) & (elements.count &- 1)] = element
        count &+= 1
    }

    /// Puts an element before the first.
    package mutating func prepend(_ element: Element) {
        if count == elements.count { grow() }
        head = (head &- 1) & (elements.count &- 1)
        elements[head] = element
        count &+= 1
    }

    /// Allocates now what the first element would.
    package mutating func reserve() {
        if elements.isEmpty { grow() }
    }

    package mutating func removeFirst(_ n: Int = 1) {
        precondition(n <= count, "More removed than the ring has")
        head = count == n ? 0 : (head &+ n) & (elements.count &- 1)
        count &-= n
    }

    package mutating func removeLast(_ n: Int = 1) {
        precondition(n <= count, "More removed than the ring has")
        count &-= n
    }

    package mutating func popFirst() -> Element? {
        guard let element = first else { return nil }
        removeFirst()
        return element
    }

    package mutating func removeAll() { (head, count) = (0, 0) }

    /// Puts an element that's there before all the others, which keep their order.
    package mutating func moveToFront(_ element: Element) where Element: Equatable {
        guard var position = (0..<count).first(where: { self[$0] == element }) else { return }
        while position > 0 {
            self[position] = self[position &- 1]
            position &-= 1
        }
        self[0] = element
    }

    private mutating func grow() {
        var grown = UniqueArray<Element>(repeating: filler, count: max(64, elements.count &* 2))
        for position in 0..<count {
            grown[position] = elements[(head &+ position) & (elements.count &- 1)]
        }
        elements = grown
        head = 0
    }
}
