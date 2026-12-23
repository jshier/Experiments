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
}
