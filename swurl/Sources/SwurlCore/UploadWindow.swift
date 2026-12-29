internal import Bytes

/// The next bytes of a body that HTTP/2 or HTTP/3 frames: lent, where the body is in memory, or in a buffer that files and streams
/// are read into.
///
/// What it lends is held by a reference, so it's to be let go of with ``release()`` when the request is over: a connection that's kept
/// would keep the caller's body, too.
struct UploadWindow: ~Copyable {
    private var lent: [UInt8] = []
    private var lentRange = 0..<0
    /// Empty while there's something lent.
    private var buffer = ByteBuffer(capacity: 0)

    /// What's read of a file or a stream at once: a few frames, sealed and sent together.
    static let bufferByteCount = 256 << 10

    var isEmpty: Bool { lentRange.isEmpty && buffer.isEmpty }
    var unreadByteCount: Int { lentRange.count &+ buffer.unreadByteCount }

    /// Where they are, they stay until they're consumed.
    var unread: RawSpan {
        @_lifetime(borrow self) get { lentRange.isEmpty ? buffer.unread : lent.span.bytes.extracting(lentRange) }
    }

    mutating func consume(_ count: Int) {
        guard !lentRange.isEmpty else { return buffer.consume(count) }
        precondition(count <= lentRange.count, "Consuming more than there is")
        lentRange = (lentRange.lowerBound &+ count)..<lentRange.upperBound
    }

    /// Shows a range of `bytes`, without copying it.
    ///
    /// - Precondition: It's empty.
    mutating func lend(_ bytes: [UInt8], _ range: Range<Int>) {
        precondition(isEmpty, "What's there comes first")
        (lent, lentRange) = (bytes, range)
    }

    /// Adds what `fill` writes into the buffer, which is made now if it wasn't yet.
    ///
    /// - Precondition: It's empty.
    mutating func read(_ fill: (inout MutableRawSpan, inout Int) -> Void) {
        precondition(isEmpty, "What's there comes first")
        buffer.reserveCapacity(Self.bufferByteCount)
        buffer.withFreeCapacity(fill)
    }

    /// The same with what `fill` appends.
    mutating func fill<E: Error>(_ fill: (inout OutputRawSpan) throws(E) -> Upload.Taken) throws(E) -> Upload.Taken {
        precondition(isEmpty, "What's there comes first")
        buffer.reserveCapacity(Self.bufferByteCount)
        return try buffer.fill(fill)
    }

    /// Forgets everything, and whose it was. The buffer stays for the next request.
    mutating func release() {
        (lent, lentRange) = ([], 0..<0)
        buffer.removeAll()
    }
}
