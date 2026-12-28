#if canImport(Darwin)
internal import Darwin
#endif

/// Buffers nobody uses at the moment, for whoever needs one next: many connections that are seldom busy at the same time share the memory of those that are.
///
/// It belongs to one owner, which lends the buffers: a loop, a poller's thread, a client. There's no lock, and nothing that belongs to the process. The rules:
///
/// - **Take** a buffer when there's something to put in it (a socket is ready, a message is to be sent), not before.
/// - **Give** it back at the end of the turn, if it's empty. One with bytes in it stays with its connection: ``give(_:)`` leaves it alone.
/// - Whoever reads into a buffer sees that it has room, since one that was given back has none: reading into no room looks like the end of the stream.
/// - Nothing is cleared: the next user can see what was in it. Buffers with keys or passwords are never given.
///
/// ```swift
/// if connection.received.capacity == 0 { connection.received = spares.take(16 << 10) }
/// connection.received.fill { … }
/// connection.handleMessages()
/// spares.give(&connection.received)       // Stays if half a message is left.
/// ```
///
/// It keeps a few of each size (the powers of two), and so many bytes in all; what's more is freed.
public struct SpareBuffers: ~Copyable, Sendable {
    /// Those nobody has, the last given last.
    private var buffers = UniqueArray<ByteBuffer>()
    /// How many there are of each size, by its logarithm.
    private var counts = InlineArray<64, UInt8>(repeating: 0)
    /// The bytes they have together.
    public private(set) var byteCount = 0
    /// The most buffers of a size, and bytes of all.
    public let maximumCountPerSize: Int
    public let maximumByteCount: Int

    /// - Parameters:
    ///   - maximumCountPerSize: How many buffers of between one power of two and the next are kept, 1 to 255.
    ///   - maximumByteCount: How many bytes all of them have, at most.
    public init(maximumCountPerSize: Int = 4, maximumByteCount: Int = 4 << 20) {
        precondition((1...255).contains(maximumCountPerSize) && maximumByteCount >= 0, "Room for a buffer")
        self.maximumCountPerSize = maximumCountPerSize
        self.maximumByteCount = maximumByteCount
    }

    /// How many buffers there are.
    public var count: Int { buffers.count }

    /// An empty buffer of `byteCount` bytes or more, but less than four times as many: one that was given, the last that fits, or a new one of that size.
    ///
    /// - Parameters:
    ///   - byteCount: The room needed, more than 0.
    ///   - compactionThreshold: As in ``ByteBuffer/init(capacity:compactingBelow:)``.
    public mutating func take(_ byteCount: Int, compactingBelow compactionThreshold: Int? = nil) -> ByteBuffer {
        precondition(byteCount > 0, "A buffer for nothing")
        let size = Self.size(of: byteCount)
        // (Most often there are few, and the last one fits: it's what the last connection had.)
        if counts[size] > 0 || size < 63 && counts[size &+ 1] > 0 {
            var index = buffers.count &- 1
            while index >= 0 {
                let capacity = buffers[index].capacity
                if capacity >= byteCount, Self.size(of: capacity) <= size &+ 1 {
                    buffers.swapAt(index, buffers.count &- 1)
                    var buffer = buffers.removeLast()
                    counts[Self.size(of: capacity)] &-= 1
                    self.byteCount &-= capacity
                    buffer.setCompactionThreshold(compactionThreshold)
                    return buffer
                }
                index &-= 1
            }
        }
        return ByteBuffer(capacity: byteCount, compactingBelow: compactionThreshold)
    }

    /// Takes `buffer`'s memory and leaves it with none, if it's empty: until it's replaced or grown, it's a buffer of 0 bytes. One with bytes in it isn't touched.
    ///
    /// `errno` is what it was before, so that this can come between a call that failed and the look at why.
    ///
    /// - Returns: Whether the buffer has no memory now.
    @discardableResult
    public mutating func give(_ buffer: inout ByteBuffer) -> Bool {
        guard buffer.isEmpty else { return false }
        let capacity = buffer.capacity
        guard capacity > 0 else { return true }
        var given = ByteBuffer(capacity: 0)
        swap(&given, &buffer)
        let size = Self.size(of: capacity)
        guard Int(counts[size]) < maximumCountPerSize, capacity <= maximumByteCount &- byteCount else {
            Self.drop(given)
            return true
        }
        counts[size] &+= 1
        byteCount &+= capacity
        buffers.append(given)
        return true
    }

    private static func drop(_ buffer: consuming ByteBuffer) {
        #if canImport(Darwin)
        let error = errno
        defer { errno = error }
        #endif
        _ = consume buffer
    }

    /// Frees all of them.
    public mutating func removeAll() {
        buffers = UniqueArray()
        counts = InlineArray(repeating: 0)
        byteCount = 0
    }

    /// The logarithm of the largest power of two not above `byteCount`.
    private static func size(of byteCount: Int) -> Int { 63 &- byteCount.leadingZeroBitCount }
}
