public import Bytes

/// `count` buffers of `stride` bytes in one allocation, handed out by index as ``AsyncIndexPool`` hands out indexes: a
/// task asking when every buffer is in use suspends until one is released, which goes straight to the task waiting
/// longest, and the last released is handed out first (its memory is the warmest). The memory a pool's users hold is
/// bounded by the pool, whatever their input's size.
///
/// ```swift
/// guard let buffer = await pool.acquire() else { return }    // closed
/// // Unsafe: buffer `buffer`'s bytes, to write. Safe: this task acquired it and hasn't handed it on.
/// let count = try unsafe pool.withOutputRawSpan(buffer) { output in try decode(into: &output) }
/// hand(buffer, count)                                         // whoever writes it calls `pool.release(buffer)`
/// ```
///
/// Holding an index is the right to its bytes: the pool checks ranges, not holders. Writes
/// (``withMutableBytes(_:at:count:_:)``, ``withOutputRawSpan(_:_:)``, ``buffer(_:at:count:)``) are `@unsafe` for that
/// reason, as `RawStorage`'s are: they're for the task holding the index. Reads (``bytes(_:at:count:)``) are safe by
/// the same convention as `RawStorage.bytes(_:)`: they're for the holder and anyone it shares the bytes with, until it
/// releases the index. Nothing ties a span to the index: a span kept past the release, or taken without holding the
/// index, reads bytes another holder may be writing, or bytes never written.
///
/// Bytes past the buffers (`extraByteCount` at ``init(count:stride:active:waiters:extraByteCount:alignment:)``) are the
/// owner's, in the same allocation (``extraBytes``): a decoder's staging beside the buffers it fills.
///
/// A struct over the shared memory and index pool, so making one costs no allocation of its own: copies are the same
/// pool (the same buffers, the same waiters).
@frozen
public struct AsyncBufferPool: Sendable {
    /// The buffers: indexes `0..<count`.
    public let count: Int
    /// Bytes from one buffer's start to the next's: each buffer's size.
    public let stride: Int
    /// Bytes after the buffers for the owner's own use (``extraBytes``).
    public let extraByteCount: Int
    /// The buffers' memory, buffer `i` at `i * stride`, then the extra bytes: for owners that compute their own
    /// offsets within a buffer (a carry region before each block).
    public let storage: RawStorage
    /// Which buffers are free.
    @export(implementation) let indexes: AsyncIndexPool

    /// - Parameters:
    ///   - count: The buffers. A pool of none hands nothing out: ``acquire()`` waits until ``close()``.
    ///   - stride: Each buffer's size, in bytes.
    ///   - active: Buffers handed out until ``activateAll()`` (`0..<active`, at least one when `count` is; all of them
    ///     if `nil`): the others are never touched until then, so their pages don't become resident if they're never
    ///     activated.
    ///   - waiters: Tasks expected to wait at once, reserved for.
    ///   - extraByteCount: Bytes after the buffers for the owner's own use.
    ///   - alignment: The storage's alignment (`RawStorage`'s default if `nil`); buffers keep it when `stride` is a
    ///     multiple of it.
    /// - Precondition: `count`, `stride`, and `extraByteCount` aren't negative, and `count * stride + extraByteCount`
    ///   fits an `Int`.
    @inlinable
    public init(count: Int, stride: Int, active: Int? = nil, waiters: Int = 4, extraByteCount: Int = 0, alignment: Int? = nil) {
        precondition(count >= 0 && stride >= 0 && extraByteCount >= 0, "a buffer pool of a negative size")
        self.count = count
        self.stride = stride
        self.extraByteCount = extraByteCount
        // `*` and `+` trap on overflow: no wrapped size is ever allocated.
        storage = RawStorage(byteCount: count * stride + extraByteCount, alignment: alignment)
        indexes = AsyncIndexPool(count: count, active: active, waiters: waiters)
    }

    // MARK: Handing out

    /// The buffers handed out now: all of them once ``activateAll()`` has run.
    @inlinable
    public var activeCount: Int { indexes.activeCount }

    /// Tasks waiting in ``acquire()``.
    @inlinable
    public var waiting: Int { indexes.waiting }

    /// A free buffer's index now, or `nil` if there's none or the pool is closed.
    @inlinable
    public func tryAcquire() -> Int? {
        indexes.tryAcquire()
    }

    /// Takes a free buffer's index, suspending until one is released if there's none.
    ///
    /// - Returns: `nil` once the pool is closed.
    @inlinable
    public nonisolated(nonsending) func acquire() async -> Int? {
        await indexes.acquire()
    }

    /// Returns buffer `index`: to the task waiting longest, if any.
    ///
    /// - Precondition: `index` was acquired and not yet released (an index outside the pool traps; a second release
    ///   of one isn't detected, and would hand the buffer to two holders).
    @inlinable
    public func release(_ index: Int) {
        precondition(UInt(bitPattern: index) < UInt(bitPattern: count), "a buffer released that isn't a pool's")
        indexes.release(index)
    }

    /// Hands out every buffer from now on.
    @inlinable
    public func activateAll() {
        indexes.activateAll()
    }

    /// Stops handing out buffers: tasks waiting in ``acquire()`` get `nil`, and so do later calls. Released buffers
    /// still come back.
    @inlinable
    public func close() {
        indexes.close()
    }

    // MARK: Bytes

    /// The bytes of buffer `index` from `offset`, to read while the index is held.
    ///
    /// - Precondition: `index` is below ``count``, and `offset..<(offset + byteCount)` within ``stride``.
    @inlinable @inline(__always) @_lifetime(borrow self)
    public func bytes(_ index: Int, at offset: Int = 0, count byteCount: Int) -> RawSpan {
        let start = start(index, offset, byteCount)
        // The storage's span borrows the local copy; the pool holds the storage as long as it lives, which the borrow
        // of the pool outlasts.
        let storage = storage
        let span = storage.bytes(start..<(start &+ byteCount))
        // Unsafe: the span's lifetime moved from the local copy to the pool. Safe: the pool owns the storage.
        return unsafe _overrideLifetime(span, borrowing: self)
    }

    /// Calls `body` with the bytes of buffer `index` from `offset`, to read and write in place.
    ///
    /// Unsafe: nothing stops another holder's span over these bytes. The caller holds `index` and hasn't shared it.
    ///
    /// - Precondition: `index` is below ``count``, and `offset..<(offset + byteCount)` within ``stride``.
    @unsafe @export(implementation) @inline(__always)
    public func withMutableBytes<R: ~Copyable, E: Error>(
        _ index: Int, at offset: Int = 0, count byteCount: Int, _ body: (inout MutableRawSpan) throws(E) -> R
    ) throws(E) -> R {
        let start = start(index, offset, byteCount)
        // Unsafe: writes the shared storage. Safe: within buffer `index` (checked), the caller's alone by this
        // method's rule.
        return try unsafe storage.withMutableBytes(start..<(start &+ byteCount), body)
    }

    /// Calls `body` with an empty output span over the whole of buffer `index`: what it appends overwrites the
    /// buffer from its start.
    ///
    /// Unsafe as ``withMutableBytes(_:at:count:_:)``: the caller holds `index` and hasn't shared it.
    ///
    /// - Precondition: `index` is below ``count``, and `body` leaves the output span it was given in place.
    @unsafe @export(implementation) @inline(__always)
    public func withOutputRawSpan<R: ~Copyable, E: Error>(
        _ index: Int, _ body: (inout OutputRawSpan) throws(E) -> R
    ) throws(E) -> R {
        let start = start(index, 0, stride)
        // Unsafe: writes the shared storage. Safe: within buffer `index` (checked), the caller's alone by this
        // method's rule.
        return try unsafe storage.withOutputRawSpan(overwriting: start..<(start &+ stride), body)
    }

    /// A pointer to buffer `index`'s byte `offset`, for code that reads or writes through pointers (a decoder's
    /// output). Only the start is checked: prefer ``buffer(_:at:count:)`` when the length is known.
    ///
    /// - Precondition: `index` is below ``count``, and `offset` within the buffer (0 through ``stride``).
    @unsafe @inlinable @inline(__always)
    public func pointer(_ index: Int, at offset: Int = 0) -> UnsafeMutableRawPointer {
        let start = start(index, offset, 0)
        // Unsafe: a pointer into the storage. Safe: within buffer `index` (checked); no access here.
        return unsafe storage.base + start
    }

    /// `byteCount` bytes of buffer `index` from `offset`, for code that reads or writes through pointers, the whole
    /// range checked.
    ///
    /// - Precondition: `index` is below ``count``, and `offset..<(offset + byteCount)` within ``stride``.
    @unsafe @inlinable @inline(__always)
    public func buffer(_ index: Int, at offset: Int = 0, count byteCount: Int) -> UnsafeMutableRawBufferPointer {
        let start = start(index, offset, byteCount)
        // Unsafe: a buffer over the storage. Safe: within buffer `index` (checked); no access here.
        return unsafe UnsafeMutableRawBufferPointer(start: storage.base + start, count: byteCount)
    }

    /// The ``extraByteCount`` bytes after the buffers: the owner's alone, never a buffer's.
    @unsafe @inlinable
    public var extraBytes: UnsafeMutableRawBufferPointer {
        // Unsafe: a buffer over the storage's tail. Safe: the pool allocated `extraByteCount` bytes after its buffers;
        // no buffer's range reaches them.
        unsafe UnsafeMutableRawBufferPointer(start: storage.base + count &* stride, count: extraByteCount)
    }

    /// Buffer `index`'s byte `offset` in the storage, after checking `byteCount` bytes from there are the buffer's:
    /// one comparison per bound, unsigned.
    @inlinable @inline(__always)
    func start(_ index: Int, _ offset: Int, _ byteCount: Int) -> Int {
        precondition(
            UInt(bitPattern: index) < UInt(bitPattern: count) && UInt(bitPattern: offset) <= UInt(bitPattern: stride)
                && UInt(bitPattern: byteCount) <= UInt(bitPattern: stride &- offset),
            "bytes outside a pool's buffer"
        )
        return index &* stride &+ offset
    }
}
