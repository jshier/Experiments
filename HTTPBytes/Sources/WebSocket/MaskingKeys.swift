import Bytes
import BytesCrypto
#if canImport(Darwin)
import Darwin
#endif

/// A client's masking keys (RFC 6455 §5.3, §10.3): from the system's generator, unpredictable to whoever chooses the payloads, and drawn many at a time, since
/// asking for four bytes costs what asking for a hundred does. A server draws none, and has no memory for them; a client that says little has little.
///
/// (`@usableFromInline` for its metadata: another module that ends a connection refers to it, and doesn't link otherwise.)
@safe @usableFromInline
struct MaskingKeys: ~Copyable, @unchecked Sendable {
    /// The first batch, and the largest: four times as many each time. (On an M1 Max a key of 1,024 costs about 0.1 ns, the seed included: more would save nothing.)
    static let firstBatch = 64, largestBatch = 1024

    /// The end of those drawn, and how many are left before it.
    ///
    /// Unsafe: a pointer to memory of its own. Safe: only `refill()` sets it, to the end of a batch it has filled; no copy exists; `deinit`, `refill()` and `removeAll()` free it,
    /// and the last two then replace it.
    private var end: UnsafeMutablePointer<UInt32>?
    private var left = 0
    private var batch = 0
    private let source: (@Sendable (inout MutableRawSpan) -> Void)?

    init(source: (@Sendable (inout MutableRawSpan) -> Void)?) { self.source = source }

    deinit {
        // Unsafe and safe as above.
        if let end = unsafe end { unsafe (end - batch).deallocate() }
    }

    /// Whether the next has to be drawn.
    @inline(__always)
    var isEmpty: Bool { left == 0 }

    @inline(__always)
    mutating func next() -> UInt32 {
        if isEmpty { refill() }
        // Unsafe and safe as above: there's one at least.
        return unsafe takeFirst()
    }

    /// The next one, which there must be.
    @unsafe @inline(__always)
    mutating func takeFirst() -> UInt32 {
        let key = unsafe end.unsafelyUnwrapped[0 &- left]
        left &-= 1
        return key
    }

    /// Forgets those that are left, and gives their memory back: the next batch is a small one again.
    mutating func removeAll() {
        // Unsafe and safe as above: `end` goes with the memory.
        if let end = unsafe end { unsafe (end - batch).deallocate() }
        unsafe end = nil
        left = 0
        batch = 0
    }

    @inline(never)
    private mutating func refill() {
        // Unsafe and safe as above: the memory is initialized before anything reads it.
        if batch < Self.largestBatch {
            if let end = unsafe end { unsafe (end - batch).deallocate() }
            batch = batch == 0 ? Self.firstBatch : batch &* 4
            let start = UnsafeMutablePointer<UInt32>.allocate(capacity: batch)
            unsafe start.initialize(repeating: 0, count: batch)
            unsafe end = start + batch
        }
        let start = unsafe end.unsafelyUnwrapped - batch
        var bytes = unsafe MutableRawSpan(_unsafeStart: UnsafeMutableRawPointer(start), byteCount: batch &* 4)
        if let source { source(&bytes) } else { Self.expandFromSystem(&bytes) }
        left = batch
    }

    /// The keystream of AES-128 in counter mode under a key drawn from the system for this batch alone, and forgotten with it: as unpredictable as the system's own
    /// generator, for less than half of what that costs for as many.
    private static func expandFromSystem(_ bytes: inout MutableRawSpan) {
        var seed = InlineArray<16, UInt8>(repeating: 0)
        var span = seed.mutableSpan
        var room = span.mutableBytes
        drawFromSystem(&room)
        var counter = AES.Counter(littleEndianFrom: 0)
        AES(key: seed.span.bytes).counterMode(&bytes, counter: &counter)
    }

    static func drawFromSystem(_ bytes: inout MutableRawSpan) {
        #if canImport(Darwin)
        // Unsafe: a pointer for the C function. Safe: it fills the span's bytes.
        bytes.withUnsafeMutableBytes { unsafe arc4random_buf($0.baseAddress, $0.count) }
        #else
        var generator = SystemRandomNumberGenerator()
        for offset in stride(from: 0, to: bytes.byteCount &- 7, by: 8) { bytes.storeBytes(of: generator.next(), toByteOffset: offset, as: UInt64.self) }
        #endif
    }
}
