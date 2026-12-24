package import Bytes

// What a stream (or a CRYPTO stream) keeps in memory: sent bytes until they're acknowledged, received ones until they're
// read. Both are rings of a power of two bytes that start small, double as they need up to a limit, and start again at
// their first byte whenever they empty, so a stream that keeps up stays in the same cached memory.

/// The bytes of a stream from `base` on, in a ring.
package struct StreamRing: Sendable {
    private var storage: RawStorage?
    /// Where byte `base` is in the storage.
    private var head = 0
    package private(set) var capacity = 0

    package init() {}

    /// Makes room for `needed` bytes from the ring's first, keeping the first `kept`.
    ///
    /// - Precondition: `kept` bytes are there.
    package mutating func reserve(_ needed: Int, keeping kept: Int) {
        guard needed > capacity else { return }
        precondition(kept >= 0 && kept <= capacity, "More bytes to keep than there are")
        var grown = max(capacity, 1 << 14)
        while grown < needed {
            grown &*= 2
        }
        let new = RawStorage(byteCount: grown)
        if let old = storage, kept > 0 {
            let first = min(kept, capacity &- head)
            // Unsafe: copies between two allocations. Safe: `kept` bytes from `head`, wrapping, are the old ring's, and the
            // new one is larger; no one else has either.
            unsafe new.base.copyMemory(from: old.base + head, byteCount: first)
            unsafe (new.base + first).copyMemory(from: old.base, byteCount: kept &- first)
        }
        (storage, capacity, head) = (new, grown, 0)
    }

    /// Gives the memory away, for another ring, which starts empty.
    package mutating func take() -> StreamRing {
        var ring = StreamRing()
        swap(&ring, &self)
        ring.head = 0
        return ring
    }

    /// Copies bytes in, `offset` from the ring's first.
    ///
    /// - Precondition: ``reserve(_:keeping:)`` made room for them.
    @inline(__always)
    package mutating func write(_ bytes: RawSpan, at offset: Int) {
        let count = bytes.byteCount
        guard count > 0 else { return }
        precondition(offset >= 0 && offset &+ count <= capacity, "Bytes past the ring's room")
        guard let storage else { return }
        let start = (head &+ offset) & (capacity &- 1), first = min(count, capacity &- start)
        // Unsafe: writes into the allocation. Safe: `start` is in it, `first` ends within it, and the rest, which `count`
        // up to `capacity` keeps before `start`, goes to its beginning. The source is another object's memory.
        bytes.withUnsafeBytes { source in
            unsafe (storage.base + start).copyMemory(from: source.baseAddress!, byteCount: first)
            if first < count { unsafe storage.base.copyMemory(from: source.baseAddress! + first, byteCount: count &- first) }
        }
    }

    /// Calls `body` with free places from `offset` on: at most `count` bytes, fewer where the ring wraps.
    package mutating func fill<E: Error>(at offset: Int, count: Int, _ body: (inout OutputRawSpan) throws(E) -> Void) throws(E) -> Int {
        precondition(offset >= 0 && count > 0 && offset &+ count <= capacity, "Bytes past the ring's room")
        guard let storage else { return 0 }
        let start = (head &+ offset) & (capacity &- 1), end = min(start &+ count, capacity)
        // Unsafe: the storage is shared by reference. Safe: this ring owns it, and no span of it lives during a mutation.
        return try unsafe storage.withOutputRawSpan(overwriting: start..<end) { output throws(E) in
            try body(&output)
            return output.byteCount
        }
    }

    /// The bytes from `offset` on, up to `count`, as far as they're in one piece.
    @inline(__always) @_lifetime(borrow self)
    package func bytes(at offset: Int, count: Int) -> RawSpan {
        guard count > 0, let storage else { return RawSpan() }
        precondition(offset >= 0 && offset &+ count <= capacity, "Bytes past the ring's room")
        let start = (head &+ offset) & (capacity &- 1)
        // Unsafe: a span whose lifetime is set by hand. Safe: within the storage, which this ring keeps; writing to the
        // ring needs a mutation of it, which the borrow excludes.
        let span = unsafe RawSpan(_unsafeStart: storage.base + start, byteCount: min(count, capacity &- start))
        return unsafe _overrideLifetime(span, borrowing: self)
    }

    /// Copies `count` bytes from `offset` on into `output`.
    @inline(__always)
    package func copy(at offset: Int, count: Int, into output: inout MutableRawSpan, at position: Int) {
        let first = bytes(at: offset, count: count)
        output.copyBytes(from: first, toByteOffset: position)
        if first.byteCount < count {
            output.copyBytes(from: bytes(at: offset &+ first.byteCount, count: count &- first.byteCount), toByteOffset: position &+ first.byteCount)
        }
    }

    /// Drops the ring's first `count` bytes; `isEmpty` if nothing is left after them.
    @inline(__always)
    package mutating func removeFirst(_ count: Int, isEmpty: Bool) {
        head = isEmpty || capacity == 0 ? 0 : (head &+ count) & (capacity &- 1)
    }

    /// Frees the memory.
    package mutating func release() { (storage, capacity, head) = (nil, 0, 0) }
}

/// A stream's sending side: what was written and isn't acknowledged, what of it was never sent, and what was lost.
package struct SendBuffer: ~Copyable, Sendable {
    private var ring = StreamRing()
    /// Everything before it is acknowledged, and gone.
    package private(set) var base: UInt64 = 0
    /// The end of what was written.
    package private(set) var end: UInt64 = 0
    /// The first byte never sent.
    package private(set) var next: UInt64 = 0
    /// What is acknowledged past `base`.
    private var acknowledged = NumberRanges()
    /// What is to be sent again.
    package private(set) var lost = NumberRanges()
    /// The most bytes kept.
    package private(set) var limit: Int
    /// Where the bytes end that fit before the limit last grew.
    private var growth: UInt64 = 0

    package init(limit: Int) { self.limit = limit }

    /// Doubles the limit, up to `maximum`, if everything written was sent, and a round trip has passed since it last grew.
    package mutating func growIfStarved(upTo maximum: Int) {
        guard next == end, lost.isEmpty, limit < maximum, base >= growth else { return }
        limit = min(limit &* 2, maximum)
        growth = end
    }

    /// The bytes there's room for.
    package var freeByteCount: Int { limit &- Int(end &- base) }
    package var isAcknowledged: Bool { base == end }
    package var hasLost: Bool { !lost.isEmpty }

    /// Copies as much of `bytes` in as there's room for, and returns how much.
    package mutating func append(_ bytes: RawSpan) -> Int {
        let count = min(bytes.byteCount, freeByteCount), kept = Int(end &- base)
        guard count > 0 else { return 0 }
        ring.reserve(kept &+ count, keeping: kept)
        ring.write(bytes.extracting(first: count), at: kept)
        end &+= UInt64(count)
        return count
    }

    /// Lets `body` write up to `count` bytes in place, and returns how many it did.
    package mutating func append<E: Error>(upTo count: Int, _ body: (inout OutputRawSpan) throws(E) -> Void) throws(E) -> Int {
        let count = min(count, freeByteCount), kept = Int(end &- base)
        guard count > 0 else { return 0 }
        ring.reserve(kept &+ count, keeping: kept)
        let written = try ring.fill(at: kept, count: count, body)
        end &+= UInt64(written)
        return written
    }

    /// What to send next, at most `count` bytes: what was lost first, then what's new, up to `newLimit`.
    package func nextRange(upTo count: Int, newLimit: UInt64) -> Range<UInt64>? {
        guard count > 0 else { return nil }
        if let range = lost.first { return range.lowerBound..<min(range.upperBound, range.lowerBound &+ UInt64(count)) }
        let limit = min(end, newLimit)
        return next < limit ? next..<min(limit, next &+ UInt64(count)) : nil
    }

    /// Copies `range` into a packet, and counts it as sent.
    package mutating func send(_ range: Range<UInt64>, into output: inout MutableRawSpan, at position: Int) {
        ring.copy(at: Int(range.lowerBound &- base), count: Int(range.upperBound &- range.lowerBound), into: &output, at: position)
        if range.lowerBound < next { lost.remove(range) }
        next = max(next, range.upperBound)
    }

    /// A packet with `range` arrived.
    package mutating func acknowledge(_ range: Range<UInt64>) {
        guard range.upperBound > base else { return }
        if !lost.isEmpty { lost.remove(range) }
        var newBase = base
        if range.lowerBound <= base, acknowledged.isEmpty {
            newBase = range.upperBound
        } else {
            acknowledged.insert(max(range.lowerBound, base)..<range.upperBound)
            if let first = acknowledged.first, first.lowerBound == base {
                newBase = first.upperBound
                acknowledged.removeFirst()
            }
        }
        ring.removeFirst(Int(newBase &- base), isEmpty: newBase == end)
        base = newBase
    }

    /// A packet with `range` was lost: whatever of it isn't acknowledged is sent again.
    package mutating func lose(_ range: Range<UInt64>) {
        let start = max(range.lowerBound, base)
        guard start < range.upperBound else { return }
        lost.insert(start..<range.upperBound)
        guard !acknowledged.isEmpty else { return }
        for index in 0..<acknowledged.count {
            lost.remove(acknowledged.ranges[index])
        }
    }

    /// Nothing that was sent arrived, and it's as if it hadn't been sent. (Nothing may have been acknowledged.)
    package mutating func rewind() {
        precondition(base == 0 && acknowledged.isEmpty, "Rewound past what arrived")
        next = 0
        lost = NumberRanges()
    }

    /// Gives the memory away: nothing more is sent.
    package mutating func release() -> StreamRing {
        let ring = ring.take()
        (base, next) = (end, end)
        acknowledged = NumberRanges()
        lost = NumberRanges()
        return ring
    }

    /// Takes a ring to use, before anything is written.
    package mutating func use(_ ring: StreamRing) { self.ring = ring }
}

/// A stream's receiving side: what has arrived and wasn't read, in order and beyond gaps.
package struct ReceiveBuffer: ~Copyable, Sendable {
    /// The most pieces beyond gaps kept: a sender of every other byte would otherwise cost 16 bytes for each.
    package static var maximumPieceCount: Int { 4096 }

    private var ring = StreamRing()
    /// The first byte not read.
    package private(set) var base: UInt64 = 0
    /// The end of what arrived without a gap.
    package private(set) var end: UInt64 = 0
    /// The end of what arrived.
    package private(set) var highest: UInt64 = 0
    /// What arrived past `end`.
    private var pieces = NumberRanges()
    /// Whether bytes are counted but not kept.
    package private(set) var isDiscarding = false

    package init() {}

    /// The bytes that can be read, as far as they're in one piece.
    package var readable: RawSpan {
        @inline(__always) @_lifetime(borrow self) get { ring.bytes(at: 0, count: Int(end &- base)) }
    }

    /// The same as an address, for a caller that can't return a borrow of this buffer: valid until its next mutation.
    @unsafe package var readableRegion: UnsafeRawBufferPointer {
        @inline(__always) get { readable.withUnsafeBytes { unsafe $0 } }
    }

    package var readableByteCount: Int { Int(end &- base) }

    /// Keeps the bytes at `offset`; the caller has checked them against the flow-control limit, which bounds the memory.
    ///
    /// - Throws: `.protocolViolation` for bytes that differ from ones at the same place, `.internalError` for more pieces
    ///   than are kept.
    @inline(__always)
    package mutating func insert(_ bytes: RawSpan, at offset: UInt64) throws(QUICTransportErrorCode) {
        let upper = offset &+ UInt64(bytes.byteCount)
        // In order, nothing beyond a gap: nearly all.
        if offset == end, pieces.isEmpty, !isDiscarding {
            let position = Int(end &- base)
            ring.reserve(position &+ bytes.byteCount, keeping: position)
            ring.write(bytes, at: position)
            end = upper
            highest = max(highest, upper)
            return
        }
        try insertOutOfOrder(bytes, offset..<upper)
    }

    /// Gives the memory away, once everything was read.
    package mutating func takeRing() -> StreamRing { ring.take() }

    /// Takes a ring to use, before anything has arrived.
    package mutating func use(_ ring: StreamRing) { self.ring = ring }

    @inline(never)
    private mutating func insertOutOfOrder(_ bytes: RawSpan, _ range: Range<UInt64>) throws(QUICTransportErrorCode) {
        highest = max(highest, range.upperBound)
        guard !isDiscarding else { (base, end) = (highest, highest); return }
        guard range.upperBound > base, range.lowerBound < range.upperBound else { return }
        // (Not up to `highest`, which an empty frame moves without bringing anything.)
        let kept = max(end, pieces.last?.upperBound ?? 0)
        ring.reserve(Int(max(kept, range.upperBound) &- base), keeping: Int(kept &- base))
        // Copy what's new, compare what isn't (RFC 9000, 2.2: different data at the same place may be a violation).
        var position = max(range.lowerBound, base)
        while position < range.upperBound {
            var known = position..<position
            if position < end {
                known = position..<min(end, range.upperBound)
            } else {
                let index = pieces.firstIndex(endingAtOrAfter: position &+ 1)
                if index < pieces.count, pieces.ranges[index].lowerBound < range.upperBound {
                    known = max(position, pieces.ranges[index].lowerBound)..<min(pieces.ranges[index].upperBound, range.upperBound)
                } else {
                    known = range.upperBound..<range.upperBound
                }
            }
            if position < known.lowerBound {
                let new = Int(position &- range.lowerBound)..<Int(known.lowerBound &- range.lowerBound)
                ring.write(bytes.extracting(new), at: Int(position &- base))
            }
            var compared = known.lowerBound
            while compared < known.upperBound {
                let mine = ring.bytes(at: Int(compared &- base), count: Int(known.upperBound &- compared))
                let start = Int(compared &- range.lowerBound)
                guard Self.areEqual(mine, bytes.extracting(start..<(start &+ mine.byteCount))) else { throw .protocolViolation }
                compared &+= UInt64(mine.byteCount)
            }
            position = max(known.upperBound, position)
        }
        if range.lowerBound <= end {
            end = max(end, range.upperBound)
            while let first = pieces.first, first.lowerBound <= end {
                end = max(end, first.upperBound)
                pieces.removeFirst()
            }
        } else {
            pieces.insert(range)
            guard pieces.count <= Self.maximumPieceCount else { throw .internalError }
        }
    }

    private static func areEqual(_ a: RawSpan, _ b: RawSpan) -> Bool {
        for index in 0..<a.byteCount where a.byte(at: index) != b.byte(at: index) {
            return false
        }
        return true
    }

    /// Drops the first `count` readable bytes.
    ///
    /// - Precondition: There are that many.
    @inline(__always)
    package mutating func consume(_ count: Int) {
        precondition(count >= 0 && count <= readableByteCount, "More bytes consumed than there are")
        base &+= UInt64(count)
        ring.removeFirst(count, isEmpty: base == highest)
    }

    /// Whether nothing waits to be read or for a gap to fill, and `offset` is where the next byte goes.
    package func isNext(_ offset: UInt64) -> Bool { offset == end && base == end && pieces.isEmpty }

    /// Counts bytes read without being kept, where ``isNext(_:)`` says the next ones go.
    package mutating func skip(_ count: Int) {
        end &+= UInt64(count)
        (base, highest) = (end, max(highest, end))
    }

    /// Frees the memory: from now on bytes are counted, not kept.
    ///
    /// - Parameter size: The stream's final size, if it's known: all of it counts as arrived.
    package mutating func discard(finalSize size: UInt64 = 0) {
        isDiscarding = true
        highest = max(highest, size)
        ring.release()
        pieces = NumberRanges()
        (base, end) = (highest, highest)
    }
}
