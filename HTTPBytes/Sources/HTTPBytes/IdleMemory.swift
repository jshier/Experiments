package import Bytes

// What a connection gives back when it's idle: memory that something unusual took. What usual traffic takes stays, so that the next request doesn't allocate.

package extension ByteBuffer {
    /// Frees the memory of a buffer with nothing in it, if that's more than 4 KB: it has no room then, until `makeRoom(for:)` makes some.
    mutating func releaseIfEmpty() {
        if isEmpty, capacity > 4 << 10 { self = ByteBuffer(capacity: 0) }
    }
}

package extension UniqueArray where Element: ~Copyable {
    /// Moves up to eight elements that are left of many into memory of their size.
    mutating func releaseCapacity() {
        guard count <= 8, capacity > 32 else { return }
        var kept = UniqueArray(capacity: 8)
        while !isEmpty { kept.append(remove(at: 0)) }
        self = kept
    }
}
