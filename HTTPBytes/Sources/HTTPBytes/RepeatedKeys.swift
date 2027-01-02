internal import Bytes

/// Where the keys of a field's many members are, to find those that are given more than once: RFC 9651 wants at least 1,024 members of a dictionary to be taken (§3.2), a peer may send
/// more, and comparing each key with all others takes their number's square. (Up to ``most`` members are compared like that, as they're read, without memory.)
///
/// The keys are sorted, so that equal ones are side by side. (Hashes would be quicker until somebody chose keys with the same one.)
@usableFromInline
struct RepeatedKeys {
    struct Place {
        /// Where the key starts; after ``merge(in:)``, where it starts the first time, and the last time.
        var first: Int, last: Int
        var byteCount: Int
    }

    /// The most members that are compared with each other.
    @inlinable static var most: Int { 16 }

    /// The keys in order, after ``merge(in:)`` each of them once.
    private(set) var places: [Place] = []
    /// Whether letters are compared without case.
    let ignoresCase: Bool

    /// - Parameter count: How many keys there will be, if that's known.
    init(count: Int = 0, ignoringCase: Bool = false) {
        ignoresCase = ignoringCase
        places.reserveCapacity(count)
    }

    /// Takes note of the next member's key.
    mutating func append(start: Int, byteCount: Int) { places.append(Place(first: start, last: start, byteCount: byteCount)) }

    /// Leaves each key once, at its first place, with its last one beside it.
    mutating func merge(in bytes: RawSpan) {
        let ignoresCase = ignoresCase
        places.sort { a, b in
            let difference = Self.difference(a, b, in: bytes, ignoringCase: ignoresCase)
            return difference == 0 ? a.first < b.first : difference < 0
        }
        var kept = 0
        for index in places.indices {
            if kept > 0, Self.difference(places[kept &- 1], places[index], in: bytes, ignoringCase: ignoresCase) == 0 {
                places[kept &- 1].last = places[index].last
            } else {
                places[kept] = places[index]
                kept &+= 1
            }
        }
        places.removeLast(places.count &- kept)
        places.sort { $0.first < $1.first }
    }

    /// Below zero, zero, or above it, as `a`'s key is before `b`'s, the same, or after it: an order that's quick to find, not the alphabet's (shorter ones come first).
    private static func difference(_ a: Place, _ b: Place, in bytes: RawSpan, ignoringCase ignoresCase: Bool) -> Int {
        guard a.byteCount == b.byteCount else { return a.byteCount &- b.byteCount }
        for offset in 0..<a.byteCount {
            var first = bytes.byte(at: a.first &+ offset), second = bytes.byte(at: b.first &+ offset)
            if ignoresCase { (first, second) = (first.asciiLowercased, second.asciiLowercased) }
            if first != second { return Int(first) &- Int(second) }
        }
        return 0
    }
}
