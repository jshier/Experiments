internal import Bytes

// Streaming for formats made of blocks that decode whole: the LZ4 frame format (`LZ4FrameDecoder`) and Apple's LZFSE
// and LZ4 frames (`AppleFrameStream`). A block's compressed bytes are decoded at once, from the input when it holds them
// all, or from a carry (`InputCarry`) where they're collected when they arrive in pieces; so the decoders consume all
// their input and declare a unit of 1, and a `Pipeline`'s buffer needn't hold a 4 MiB block.
//
// Output goes straight into the caller's buffer, after its history (`ChunkedDecompressor`'s history mode), when the block
// fits the room left; when it doesn't fit even a fresh buffer, it's decoded into a window (`BlockWindow`) after a copy of
// the history and delivered from there. A caller without history buffers (`decompress(_:into:)` on an `OutputRawSpan`)
// goes through `HistoryBuffer`, which plays the history buffer's part.

/// A unit of input (a header, a whole compressed block) that arrived in pieces, collected until it's whole.
@safe
struct InputCarry: ~Copyable {
    private var memory = GrowableWorkspace()
    /// The bytes of the current unit collected so far: 0 while the unit is read from the input itself.
    private(set) var count = 0

    /// Whether nothing is collected.
    var isEmpty: Bool { count == 0 }

    /// `byteCount` contiguous bytes of the current unit, which starts at the input's `position` (or in the carry, if
    /// collecting began): where they are, and where the readable bytes end (for decoders' wide loads). `nil` when the
    /// input ran out first: what it had was collected (and `position` moved past it).
    ///
    /// Call ``consume(_:position:)`` once the unit is used; until then, calls for a longer prefix of the same unit
    /// continue it.
    @unsafe
    mutating func unit(
        _ byteCount: Int, input: UnsafeRawPointer, count available: Int, position: inout Int
    ) -> (start: UnsafeRawPointer, limit: UnsafeRawPointer)? {
        // Unsafe: pointers into the input and the carry. Safe: the input holds `available` bytes; the carry, `count`
        // collected bytes in an allocation of at least `byteCount`.
        if count == 0, available &- position >= byteCount {
            return unsafe (input + position, input + available)
        }
        let copied = min(byteCount &- count, available &- position)
        if copied > 0 {
            // Grown as bytes arrive (doubling), never to a size the unit's header only claims.
            let needed = count &+ copied
            if needed > memory.byteCount {
                // Pairwise: `max` of three arguments is variadic, an array per call.
                memory.grow(to: min(byteCount, max(needed, max(memory.byteCount &* 2, 4096))), preserving: count, zeroed: false)
            }
            unsafe LZCopy.exact(memory.base! + count, input + position, copied)
            position &+= copied
            count &+= copied
        }
        // Units are at least 4 bytes, so a whole one in the carry means it was allocated.
        guard count >= byteCount, let base = unsafe memory.base else { return nil }
        return unsafe (UnsafeRawPointer(base), UnsafeRawPointer(base + byteCount))
    }

    /// Ends the current unit, `byteCount` bytes long: the input moves past it (or the carry empties).
    mutating func consume(_ byteCount: Int, position: inout Int) {
        if count > 0 {
            count = 0
        } else {
            position &+= byteCount
        }
    }

    /// Drops a partial unit (a new stream).
    mutating func reset() {
        count = 0
    }

    /// Frees the memory.
    mutating func free() {
        count = 0
        memory.free()
    }
}

/// A block decoded apart from the caller's buffer (it didn't fit), after a copy of the history its matches may reach,
/// and delivered from here.
@safe
struct BlockWindow: ~Copyable {
    /// Bytes past a block for decoders' 16-byte copies.
    static var slack: Int { 64 }

    private var memory = GrowableWorkspace()
    /// The block's end, and its first byte not yet delivered.
    private var end = 0
    private var next = 0

    /// Decoded bytes waiting for delivery.
    var pending: Int { end &- next }

    /// Makes room for a block of up to `blockSize` bytes after `historyCount` bytes copied from `history`.
    ///
    /// - Returns: The window's start (the first byte matches may reach), where the block goes, and the room's end.
    @unsafe
    mutating func begin(
        history: UnsafeRawPointer, historyCount: Int, blockSize: Int
    ) -> (base: UnsafeMutableRawPointer, block: UnsafeMutableRawPointer, limit: UnsafeMutableRawPointer) {
        let size = historyCount &+ blockSize &+ Self.slack
        memory.reserve(size, zeroed: false)
        // Unsafe: the copy of the history, and pointers into the window. Safe: it holds `size` bytes, the history and
        // block within them; the caller's history is `historyCount` readable bytes.
        let base = unsafe memory.base!
        if historyCount > 0 { unsafe LZCopy.exact(base, history, historyCount) }
        end = historyCount
        next = historyCount
        return unsafe (base, base + historyCount, base + memory.byteCount)
    }

    /// Records the block's decoded size, `count` bytes after the history.
    mutating func decoded(_ count: Int) {
        end &+= count
    }

    /// Copies up to `room` waiting bytes to `target`.
    ///
    /// - Returns: The bytes copied.
    @unsafe
    mutating func deliver(to target: UnsafeMutableRawPointer, room: Int) -> Int {
        let count = min(end &- next, room)
        // Unsafe: a copy out of the window. Safe: `next..<next + count` is decoded, and the caller has `room` bytes.
        if count > 0 { unsafe LZCopy.exact(target, memory.base! + next, count) }
        next &+= count
        return count
    }

    /// Copies up to `room` waiting bytes to `target`, adding them to `hash` in the same pass.
    ///
    /// - Returns: The bytes copied.
    @unsafe
    mutating func deliver(to target: UnsafeMutableRawPointer, room: Int, hashing hash: inout XXHash32) -> Int {
        let count = min(end &- next, room)
        // Unsafe: a copy out of the window. Safe: `next..<next + count` is decoded, and the caller has `room` bytes.
        if count > 0 { unsafe hash.copyAndUpdate(from: memory.base! + next, to: target, count: count) }
        next &+= count
        return count
    }

    /// Drops what waits (a new stream).
    mutating func reset() {
        end = 0
        next = 0
    }

    /// Frees the memory.
    mutating func free() {
        reset()
        memory.free()
    }
}

/// A history buffer for decoders that write after their output's history, when the caller has none: decoding into an
/// `OutputRawSpan` goes into here first, `historySize` bytes of the latest output kept in front, then out.
@safe
struct HistoryBuffer: ~Copyable {
    /// The room after the history: a quarter of a chunk.
    static var room: Int { 256 << 10 }

    private var memory = GrowableWorkspace()
    /// Where the buffer's bytes end, and the first not yet delivered.
    private var end = 0
    private var next = 0

    /// Decoded bytes waiting for delivery.
    var pending: Int { end &- next }

    /// Copies waiting bytes into `output`'s free capacity.
    ///
    /// - Returns: The bytes copied.
    mutating func deliver(into output: inout OutputRawSpan) -> Int {
        let count = min(end &- next, output.freeCapacity)
        guard count > 0 else { return 0 }
        // Unsafe: a span over delivered-to-be bytes of this buffer. Safe: `next..<next + count` is decoded, and the span
        // lives only for the copy.
        let bytes = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: memory.base! + next, count: count))
        output.append(copying: bytes)
        next &+= count
        return count
    }

    /// Makes room to decode into: keeps the last `historySize` bytes in front when `full` (the decoder asked for room
    /// last time) or less than half of ``room`` is left. (Not on every call: input trickling in would move the history
    /// once per piece.)
    ///
    /// - Returns: The buffer and how much of it is history and earlier output.
    /// - Precondition: Everything was delivered.
    @unsafe
    mutating func prepare(historySize: Int, full: Bool) -> (buffer: UnsafeMutableRawBufferPointer, historyCount: Int) {
        let capacity = historySize &+ Self.room
        if memory.byteCount < capacity {
            memory.grow(to: capacity, preserving: end, zeroed: false)
        }
        // Unsafe: a move within the buffer, and a buffer pointer over it. Safe: both ranges are within its `byteCount`
        // bytes, the moved ones decoded.
        let base = unsafe memory.base!
        if full || memory.byteCount &- end < Self.room / 2 {
            let kept = min(historySize, end)
            unsafe base.copyMemory(from: base + (end &- kept), byteCount: kept)
            end = kept
            next = kept
        }
        return unsafe (UnsafeMutableRawBufferPointer(start: base, count: memory.byteCount), end)
    }

    /// Records `count` bytes decoded after the previous end.
    mutating func decoded(_ count: Int) {
        end &+= count
    }

    /// Drops the buffer's bytes (a new stream).
    mutating func reset() {
        end = 0
        next = 0
    }

    /// Frees the memory.
    mutating func free() {
        reset()
        memory.free()
    }
}

/// Where a block decodes: straight into the caller's buffer, or into the window.
enum BlockPlacement {
    /// Into the caller's buffer at its end.
    case direct
    /// Into the window, after a copy of the history.
    case window
    /// Nowhere now: the buffer has output and too little room, so it goes out first and the block starts the next one.
    case later

    /// Where a block of at most `size` bytes goes, with `room` left in a buffer of `capacity` whose first `end` bytes
    /// are history and output, for a format whose matches reach `historySize` bytes back.
    ///
    /// A block that would fit an empty buffer waits for one (``later``) only when this one has more than `historySize`
    /// bytes (output past the least history a caller copies in), and only once: `deferred` (the last call left this
    /// block for later) places it now, in the window if it still doesn't fit. A caller keeping more history than the
    /// least may have too little room after it every time; the block waited for it forever. So no two calls in a row
    /// return with nothing done.
    @inline(__always)
    static func choose(size: Int, end: Int, capacity: Int, historySize: Int, deferred: Bool) -> Self {
        if size <= capacity &- end { return .direct }
        if !deferred, size <= capacity &- historySize, end > historySize { return .later }
        return .window
    }
}
