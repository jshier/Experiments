/// A set of numbers as sorted, separate, half-open ranges: the packets received, or the parts of a stream that arrived out
/// of order, were acknowledged, or were lost. Nearly always one range or none, so an array, searched from its end.
package struct NumberRanges: Equatable, Sendable {
    package private(set) var ranges: [Range<UInt64>] = []

    package init() {}

    package var isEmpty: Bool { ranges.isEmpty }
    package var count: Int { ranges.count }
    package var first: Range<UInt64>? { ranges.first }
    package var last: Range<UInt64>? { ranges.last }

    package mutating func removeAll() { ranges.removeAll(keepingCapacity: true) }

    @discardableResult
    package mutating func removeFirst() -> Range<UInt64> { ranges.removeFirst() }

    /// The index of the first range ending at or after `number` (touching it, or past it).
    func firstIndex(endingAtOrAfter number: UInt64) -> Int {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low &+ high) &>> 1
            if ranges[middle].upperBound < number { low = middle &+ 1 } else { high = middle }
        }
        return low
    }

    package func contains(_ number: UInt64) -> Bool {
        guard let last = ranges.last, number < last.upperBound else { return false }
        if number >= last.lowerBound { return true }
        let index = firstIndex(endingAtOrAfter: number &+ 1)
        return index < ranges.count && ranges[index].contains(number)
    }

    /// Adds a range, joining those it overlaps or touches.
    package mutating func insert(_ range: Range<UInt64>) {
        guard range.lowerBound < range.upperBound else { return }
        // The usual ones: the last range grows, or a new last one starts.
        guard let last = ranges.last else { ranges.append(range); return }
        if range.lowerBound == last.upperBound {
            ranges[ranges.count &- 1] = last.lowerBound..<range.upperBound
            return
        }
        if range.lowerBound > last.upperBound { ranges.append(range); return }
        let start = firstIndex(endingAtOrAfter: range.lowerBound)
        var end = start, lower = range.lowerBound, upper = range.upperBound
        while end < ranges.count, ranges[end].lowerBound <= range.upperBound {
            lower = min(lower, ranges[end].lowerBound)
            upper = max(upper, ranges[end].upperBound)
            end &+= 1
        }
        if end == start {
            ranges.insert(range, at: start)
        } else {
            ranges[start] = lower..<upper
            if end &- start > 1 { ranges.removeSubrange((start &+ 1)..<end) }
        }
    }

    /// Removes a range's numbers.
    package mutating func remove(_ range: Range<UInt64>) {
        guard range.lowerBound < range.upperBound, !ranges.isEmpty else { return }
        var index = firstIndex(endingAtOrAfter: range.lowerBound &+ 1)
        guard index < ranges.count else { return }
        let first = ranges[index]
        if first.lowerBound < range.lowerBound {
            ranges[index] = first.lowerBound..<range.lowerBound
            index &+= 1
            if first.upperBound > range.upperBound {
                ranges.insert(range.upperBound..<first.upperBound, at: index)
                return
            }
        }
        // Those that are gone altogether, all at once: a peer can make thousands of them.
        var end = index
        while end < ranges.count, ranges[end].upperBound <= range.upperBound {
            end &+= 1
        }
        if end < ranges.count, ranges[end].lowerBound < range.upperBound { ranges[end] = range.upperBound..<ranges[end].upperBound }
        if end > index { ranges.removeSubrange(index..<end) }
    }

    /// Removes every number below `bound`.
    package mutating func removeAll(below bound: UInt64) { remove(0..<bound) }
}
