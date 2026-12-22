internal import Bytes

/// The history of the cabinet formats' LZ decoders (LZX's and Quantum's), decoded a frame of 32 KiB at a time.
///
/// A ring of whole frames, one more than the window needs, with ``slack`` bytes past it. Every frame starts at a multiple of
/// 32 KiB and no match crosses one's end, so a destination never wraps, and what a copy writes past a match's end
/// (``LZCopy/overrun``) lands in the frame after, whose bytes are farther back than the window. A source that wraps is a
/// position less than 0: the ring's size is added, and one that also runs over the ring's end is copied in two parts.
///
/// Offsets are checked against ``reach``, so bytes no frame wrote are never history.
struct FrameWindow: ~Copyable {
    static var frameSize: Int { 32768 }
    static var slack: Int { 64 }

    private var memory = GrowableWorkspace()
    /// The ring's size, a multiple of ``frameSize``.
    private(set) var size = 0
    /// Where the current frame starts in the ring.
    private(set) var start = 0
    /// The farthest back a match at the frame's start can reach: everything decoded, up to the window.
    private(set) var reach = 0
    private var windowSize = 0

    init() {}

    /// The bytes a window of `windowSize` takes.
    static func byteCount(windowSize: Int) -> Int {
        max(windowSize, frameSize) &+ frameSize &+ slack
    }

    /// Starts a stream with an empty history, making the memory the first time (and for a larger window).
    mutating func reset(windowSize: Int) {
        memory.reserve(Self.byteCount(windowSize: windowSize))
        self.windowSize = windowSize
        size = max(windowSize, Self.frameSize) &+ Self.frameSize
        start = 0
        reach = 0
    }

    mutating func free() {
        memory.free()
        size = 0
    }

    /// The ring. Unsafe: valid until the next `reset` or `free`; `size + slack` bytes.
    @unsafe var base: UnsafeMutableRawPointer { unsafe memory.base! }

    /// The frame's first `count` bytes are decoded: gives them to `output` and starts the next frame.
    ///
    /// - Precondition: `count` is at most a frame, and `output` has room for it.
    /// - Returns: Where the bytes are in `output`'s memory, for a filter to work on.
    mutating func deliver(_ count: Int, into output: inout OutputRawSpan, filter: (UnsafeMutableRawPointer) -> Void) {
        let source = unsafe base + start
        output.withFreeCapacity(byteCount: count) { span, written in
            span.withUnsafeMutableBytes { buffer in
                guard let target = buffer.baseAddress else { return }
                // Unsafe: a frame copied out of the ring. Safe: `count` bytes are in the frame and in the buffer.
                unsafe target.copyMemory(from: source, byteCount: count)
                unsafe filter(target)
            }
            written = count
        }
        reach = min(windowSize, reach &+ count)
        start &+= Self.frameSize
        if start == size { start = 0 }
    }

    /// Copies a match within the ring.
    ///
    /// - Precondition: `position + count` is within the frame, and `offset` is 1 through ``reach`` plus the bytes decoded
    ///   since the frame's start.
    @unsafe @inline(__always)
    static func copy(_ base: UnsafeMutableRawPointer, at position: Int, offset: Int, count: Int, size: Int) {
        // Unsafe: moves within the ring and its slack. Safe: the caller checked `offset` and `count`; writes end less than
        // 16 bytes past the match, reads less than 16 past the source, both within `slack` of the ring's end.
        if likely(offset <= position) {
            // (32 bytes at once for offsets of 16 and more, so fewer copies loop, changed neither count nor cycles.)
            unsafe LZCopy.match(base + position, offset: offset, count: count)
        } else {
            let source = position &- offset &+ size
            if likely(source &+ count <= size) {
                unsafe LZCopy.wild(base + position, base + source, count)
            } else {
                unsafe copyWrapped(base, at: position, from: source, count: count, size: size)
            }
        }
    }

    /// A match whose source runs over the ring's end, a byte at a time (its second part may overlap the destination).
    @unsafe @inline(never)
    static func copyWrapped(_ base: UnsafeMutableRawPointer, at position: Int, from source: Int, count: Int, size: Int) {
        var source = source
        for index in 0..<count {
            // Unsafe: byte moves. Safe: `source` is kept below `size`, and `position + count` is within the frame.
            unsafe base.storeBytes(of: base.load(fromByteOffset: source, as: UInt8.self), toByteOffset: position &+ index, as: UInt8.self)
            source &+= 1
            if source == size { source = 0 }
        }
    }
}
