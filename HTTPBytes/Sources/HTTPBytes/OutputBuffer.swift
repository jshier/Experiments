package import Bytes

package extension ByteBuffer {
    /// Makes room for `byteCount` more bytes at the end: by moving the unread ones, if that's enough, or by growing, at least to
    /// twice the size.
    mutating func makeRoom(for byteCount: Int) {
        if freeCapacity >= byteCount { return }
        if availableCapacity >= byteCount {
            compact()
        } else {
            reserveCapacity(Swift.max(capacity &* 2, unreadByteCount &+ byteCount))
        }
    }

    /// The same for bytes with a secret among them: what they're moved out of is cleared before it's freed.
    @inline(never)
    mutating func makeRoomClearing(for byteCount: Int) {
        if freeCapacity >= byteCount { return }
        if availableCapacity >= byteCount {
            compact()
            return
        }
        var bigger = ByteBuffer(capacity: Swift.max(capacity &* 2, unreadByteCount &+ byteCount))
        bigger.append(copying: unread)
        clear()
        self = bigger
    }

    /// Drops every unread byte, and writes zeros over all the buffer has room for: what was sent, or moved, is still there until something else is.
    @inline(never)
    mutating func clear() {
        removeAll()
        withFreeCapacity { span, written in
            span.withUnsafeMutableBytes { _ = unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) }
            written = 0
        }
    }
}
