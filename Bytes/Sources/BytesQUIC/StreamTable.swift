// What makes a stream for each message cheap: finding a stream by its ID in constant time, and memory that goes from a stream that's over to the next.

/// Where each open stream is: a table from stream IDs to places, open addressing in an array that's at most half full. It allocates only to grow past the most
/// streams that were ever open at a time.
///
/// (Not an array by stream number: one that's open for hours, as WebTransport's session is, would keep the places of all that came after it.)
package struct StreamIndex: ~Copyable, Sendable {
    /// (Not private: Swift 6.4 crashes on a `UniqueArray` of a private type here, "Global is external, but doesn't have external or weak linkage".)
    struct Entry: BitwiseCopyable, Sendable {
        /// `.max`, which is no stream's, for a free entry.
        var id: UInt64
        var place: Int
    }

    private var entries = UniqueArray<Entry>()
    package private(set) var count = 0
    /// What leaves as many of a hash's high bits as number the entries.
    private var shift: UInt64 = 64

    /// The golden ratio's first 16 bits, which spread the numbers near each other that streams have, and 48 of the seed's, which keep the server from choosing
    /// ones that meet: from a few ten thousand apart on, where the product goes is anyone's guess.
    private let multiplier: UInt64

    /// - Parameter seed: Random bits the peer doesn't know.
    package init(seed: UInt64) { multiplier = 0x9E37 << 48 | seed & (1 << 48 - 1) | 1 }

    /// The entry an ID belongs in: the high bits of a product, which the low ones, all that differ, reach.
    @inline(__always)
    private func home(_ id: UInt64) -> Int { Int(truncatingIfNeeded: (id &* multiplier) &>> shift) }

    /// The place of a stream, or nil if it isn't there.
    package func place(of id: UInt64) -> Int? {
        guard !entries.isEmpty else { return nil }
        var position = home(id)
        while true {
            let entry = entries[position]
            if entry.id == .max { return nil }
            if entry.id == id { return entry.place }
            position = (position &+ 1) & (entries.count &- 1)
        }
    }

    /// Adds a stream.
    ///
    /// - Precondition: It isn't there, and its ID isn't `.max`.
    package mutating func insert(_ id: UInt64, at place: Int) {
        if 2 &* (count &+ 1) > entries.count { grow() }
        put(Entry(id: id, place: place))
        count &+= 1
    }

    private mutating func put(_ entry: Entry) {
        var position = home(entry.id)
        while entries[position].id != .max {
            position = (position &+ 1) & (entries.count &- 1)
        }
        entries[position] = entry
    }

    private mutating func grow() {
        var old = UniqueArray<Entry>(repeating: Entry(id: .max, place: 0), count: max(16, entries.count &* 2))
        swap(&old, &entries)
        shift = UInt64(64 &- entries.count.trailingZeroBitCount)
        for index in 0..<old.count where old[index].id != .max {
            put(old[index])
        }
    }

    /// Removes a stream, if it's there.
    package mutating func remove(_ id: UInt64) {
        guard !entries.isEmpty else { return }
        let mask = entries.count &- 1
        var hole = home(id)
        while entries[hole].id != id {
            if entries[hole].id == .max { return }
            hole = (hole &+ 1) & mask
        }
        // Those behind it move up where that doesn't put them before the entry they belong in: no marks are left for a search to pass.
        var next = (hole &+ 1) & mask
        while entries[next].id != .max {
            if (next &- home(entries[next].id)) & mask >= (next &- hole) & mask {
                entries[hole] = entries[next]
                hole = next
            }
            next = (next &+ 1) & mask
        }
        entries[hole].id = .max
        count &-= 1
    }
}

/// The memory that streams don't need any more, for the next ones: a request on a kept connection, or a stream for a message, allocates nothing for its data.
///
/// Rings for what they receive, and ``blocks`` for what they send, within one limit.
@safe
package struct RingPool: ~Copyable {
    /// The blocks' pool, on the heap: a connection's size counts. (Not in a `HeapBlock`, whose `value` is a call, and generic: Swift 6.4 doesn't inline it here.)
    private let blockPool: UnsafeMutablePointer<BlockPool>
    /// Rings by the binary logarithm of their capacity, from ``StreamRing/smallest`` on.
    /// (Not arrays of arrays: each ring taken or kept would check twice whether they're shared.)
    /// None until one is kept.
    private var rings = UniqueArray<UniqueArray<StreamRing>>()
    /// The bytes of the rings: ``blocks`` counts its own, and these against its limit.
    package private(set) var byteCount: Int {
        get { blocks.reservedByteCount }
        set { blocks.reservedByteCount = newValue }
    }

    /// Enough for a hundred small requests at a time and their responses, or a thousand messages of up to 4 KB.
    package static var maximumByteCount: Int { 4 << 20 }
    /// The rings leave an eighth to the blocks, which make room for them down to that: enough for 500 small messages.
    private static var maximumRingByteCount: Int { maximumByteCount / 8 * 7 }
    /// Larger ones aren't kept: 256 KB.
    private static var maximumCapacity: Int { 1 << 18 }
    private static var classCount: Int { maximumCapacity.trailingZeroBitCount &- StreamRing.smallest.trailingZeroBitCount &+ 1 }

    package init() {
        // Unsafe: memory by its address. Safe: it's this pool's alone, initialized here, and freed once, in `deinit`.
        let memory = UnsafeMutablePointer<BlockPool>.allocate(capacity: 1)
        unsafe memory.initialize(to: BlockPool(limit: Self.maximumByteCount))
        unsafe blockPool = memory
    }

    deinit {
        unsafe blockPool.deinitialize(count: 1)
        unsafe blockPool.deallocate()
    }

    /// What streams send is in these.
    package var blocks: BlockPool {
        // Unsafe: the memory's address. Safe: it's there as long as this pool, and the access to it is one to this pool.
        @inline(__always) unsafeAddress { unsafe UnsafePointer(blockPool) }
        @inline(__always) unsafeMutableAddress { unsafe blockPool }
    }

    private static func classIndex(_ capacity: Int) -> Int { capacity.trailingZeroBitCount &- StreamRing.smallest.trailingZeroBitCount }

    /// Keeps a ring's memory, unless it's much, or there's enough.
    @inline(__always)
    package mutating func keep(_ ring: consuming StreamRing) {
        guard ring.capacity > 0 else { return }
        add(ring)
    }

    private mutating func add(_ ring: consuming StreamRing) {
        let capacity = ring.capacity
        guard capacity <= Self.maximumCapacity, byteCount &+ capacity <= Self.maximumRingByteCount, blocks.makeRoom(for: capacity) else { return }
        if rings.isEmpty { makeClasses() }
        byteCount &+= capacity
        rings[Self.classIndex(capacity)].append(ring)
    }

    @inline(never)
    private mutating func makeClasses() {
        rings = UniqueArray(capacity: Self.classCount)
        for _ in 0..<Self.classCount {
            rings.append(UniqueArray())
        }
    }

    /// An empty ring with room for `needed` bytes: a kept one of the size a new one would have, or of up to 16 times that; else a new one.
    package mutating func take(_ needed: Int) -> StreamRing {
        let capacity = StreamRing.capacity(for: needed)
        if byteCount >= capacity, capacity <= Self.maximumCapacity {
            let first = Self.classIndex(capacity)
            for index in first..<min(first &+ 5, Self.classCount) where !rings[index].isEmpty {
                let ring = rings[index].removeLast()
                byteCount &-= ring.capacity
                return ring
            }
        }
        var ring = StreamRing()
        ring.reserve(needed, keeping: 0)
        return ring
    }
}

// @unchecked: the blocks' pool is this one's own, changed only through `mutating` access.
extension RingPool: @unchecked Sendable {}
