internal import Bytes

/// The 32-bit xxHash (XXH32) of bytes, in one call or as they arrive: the LZ4 frame format's checksums (the content
/// checksum, each block's, and the header's byte, all with seed 0).
///
/// ```swift
/// let hash = XXHash32.hash(bytes.span.bytes)          // all at once
///
/// var hasher = XXHash32()                              // or in pieces
/// hasher.update(first)
/// hasher.update(second)
/// let same = hasher.digest
/// ```
///
/// Four 32-bit lanes take 16 bytes per round, the stripes read as elements of a typed view (``XXHash64``'s way), so the
/// loop has no bounds checks; the lanes are scalar chains, which overlap (``rounds(_:_:)``).
@safe
package struct XXHash32: Sendable {
    static var prime1: UInt32 { 0x9E37_79B1 }
    static var prime2: UInt32 { 0x85EB_CA77 }
    static var prime3: UInt32 { 0xC2B2_AE3D }
    static var prime4: UInt32 { 0x27D4_EB2F }
    static var prime5: UInt32 { 0x1656_67B1 }

    /// The four lanes' accumulators, as scalars (see ``rounds(_:_:)``).
    typealias Lanes = (UInt32, UInt32, UInt32, UInt32)

    // The lanes apart, other fields between them: stored to four adjacent words after the rounds, they were a seed LLVM's
    // SLP vectorizer grew into the rounds loop, which became one vector chain (see `rounds(_:_:)`).
    private var lane1: UInt32
    /// The seed the hash started from.
    package let seed: UInt32
    private var lane2: UInt32
    /// Bytes hashed so far (modulo 2^32, as the hash uses it), and whether they reached a whole stripe.
    private var length: UInt32 = 0
    private var lane3: UInt32
    private var reachedStripe = false
    private var lane4: UInt32
    /// Up to 15 bytes not yet in a round, in the order they came.
    private var buffer = InlineArray<16, UInt8>(repeating: 0)
    private var bufferedCount = 0

    /// Creates a hasher.
    ///
    /// - Parameter seed: The seed; the LZ4 frame format uses 0.
    package init(seed: UInt32 = 0) {
        self.seed = seed
        (lane1, lane2, lane3, lane4) = Self.startingLanes(seed)
    }

    /// The lanes, read and written together.
    private var lanes: Lanes {
        get { (lane1, lane2, lane3, lane4) }
        set { (lane1, lane2, lane3, lane4) = newValue }
    }

    @inline(__always)
    static func startingLanes(_ seed: UInt32) -> Lanes {
        (seed &+ prime1 &+ prime2, seed &+ prime2, seed, seed &- prime1)
    }

    /// The hash of `bytes`.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to hash.
    ///   - seed: The seed; the LZ4 frame format uses 0.
    /// - Returns: The 32-bit hash.
    package static func hash(_ bytes: RawSpan, seed: UInt32 = 0) -> UInt32 {
        let count = bytes.byteCount
        var hash: UInt32
        if count >= 16 {
            var lanes = startingLanes(seed)
            rounds(&lanes, bytes.chunks(of: InlineArray<16, UInt8>.self))
            hash = converge(lanes)
        } else {
            hash = seed &+ prime5
        }
        return finish(hash &+ UInt32(truncatingIfNeeded: count), bytes.extracting(droppingFirst: count & ~15))
    }

    /// The lanes' rounds over `stripes`: each lane's accumulator plus its word times prime 2, rotated left by 13, times
    /// prime 1.
    ///
    /// Four scalar chains, not one vector. In a `SIMD4<UInt32>` the four lanes are one dependent chain (`mla`, `shl`,
    /// `usra`, `mul`: 7 instructions a stripe), and 9.7 MB took 2.34 ms; as scalars the four chains overlap, 1.48 ms
    /// (6.9 GB/s, M1 Max), and with the word's product kept off the chain (``opaqueZero()``) 1.26 ms (8.1 GB/s). The
    /// lanes are a tuple and the words are read as two 64-bit halves: LLVM's SLP vectorizer turned four 32-bit word
    /// reads, and lanes kept in a `SIMD4`, back into one vector chain (`Tools/loops` must say `scalar`).
    @inline(__always)
    static func rounds(_ lanes: inout Lanes, _ stripes: Span<InlineArray<16, UInt8>>) {
        var (v1, v2, v3, v4) = lanes
        let zero = opaqueZero()
        for index in stripes.indices {
            let words = bitCast(stripes[index], to: InlineArray<2, UInt64>.self)
            let low = UInt64(littleEndian: words[0]), high = UInt64(littleEndian: words[1])
            v1 = round(v1, UInt32(truncatingIfNeeded: low), zero)
            v2 = round(v2, UInt32(truncatingIfNeeded: low &>> 32), zero)
            v3 = round(v3, UInt32(truncatingIfNeeded: high), zero)
            v4 = round(v4, UInt32(truncatingIfNeeded: high &>> 32), zero)
        }
        lanes = (v1, v2, v3, v4)
    }

    @inline(__always)
    static func round(_ accumulator: UInt32, _ input: UInt32, _ zero: UInt32) -> UInt32 {
        (accumulator &+ (input &* prime2 ^ zero)).rotatedLeft(by: 13) &* prime1
    }

    /// 0, which the optimizer can't see: XORed into each word's product, it keeps LLVM from fusing the multiply into the
    /// lane's add (`madd`, 3 cycles on the lane's chain): the product is made off the chain, which is then `add`, `ror`,
    /// `mul` (5 cycles, not 7).
    @inline(__always)
    static func opaqueZero() -> UInt32 {
        // A function returning 0, even kept out of line, was folded (LLVM propagates return values); an exported
        // variable never written can't be (another module might write it). Read once per call, never written.
        unsafe zeroStorage
    }

    /// Always 0 (see ``opaqueZero()``).
    @usableFromInline nonisolated(unsafe) static var zeroStorage: UInt32 = 0

    /// The four lanes merged into one hash, once 16 bytes or more were hashed.
    @inline(__always)
    static func converge(_ lanes: Lanes) -> UInt32 {
        lanes.0.rotatedLeft(by: 1) &+ lanes.1.rotatedLeft(by: 7) &+ lanes.2.rotatedLeft(by: 12) &+ lanes.3.rotatedLeft(by: 18)
    }

    /// The hash finished with `bytes` (fewer than 16) and avalanched.
    @inline(__always)
    static func finish(_ hash: UInt32, _ bytes: RawSpan) -> UInt32 {
        var hash = hash
        let count = bytes.byteCount
        let words = bytes.chunks(of: InlineArray<4, UInt8>.self)
        for index in words.indices {
            hash &+= UInt32(littleEndian: bitCast(words[index], to: UInt32.self)) &* prime3
            hash = hash.rotatedLeft(by: 17) &* prime4
        }
        let tail = Span<UInt8>(viewing: bytes.extracting(droppingFirst: count & ~3))
        for index in tail.indices {
            hash &+= UInt32(tail[index]) &* prime5
            hash = hash.rotatedLeft(by: 11) &* prime1
        }
        hash ^= hash &>> 15
        hash &*= prime2
        hash ^= hash &>> 13
        hash &*= prime3
        hash ^= hash &>> 16
        return hash
    }

    /// Adds `bytes` to the hash.
    ///
    /// - Parameter bytes: The next bytes.
    package mutating func update(_ bytes: RawSpan) {
        let count = bytes.byteCount
        length &+= UInt32(truncatingIfNeeded: count)
        var index = 0
        if bufferedCount > 0 {
            // Top up the partial round, a byte at a time (at most 15 bytes).
            var stash = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &stash)
            while bufferedCount < 16, index < count {
                raw.storeBytes(of: bytes.load(fromByteOffset: index, as: UInt8.self), toByteOffset: bufferedCount, as: UInt8.self)
                bufferedCount &+= 1
                index &+= 1
            }
            guard bufferedCount == 16 else { return }
            let stripe = buffer
            Self.rounds(&lanes, stripe.span.bytes.chunks(of: InlineArray<16, UInt8>.self))
            reachedStripe = true
            bufferedCount = 0
        }
        var rest = bytes.extracting(droppingFirst: index)
        if rest.byteCount >= 16 {
            Self.rounds(&lanes, rest.chunks(of: InlineArray<16, UInt8>.self))
            reachedStripe = true
            rest = rest.extracting(droppingFirst: rest.byteCount & ~15)
        }
        if rest.byteCount > 0 {
            var stash = buffer.mutableSpan
            var raw = MutableRawSpan(mutating: &stash)
            raw.copyBytes(from: rest, toByteOffset: 0)
            bufferedCount = rest.byteCount
        }
    }

    /// Adds the `count` bytes at `start` to the hash.
    @unsafe
    mutating func update(_ start: UnsafeRawPointer, count: Int) {
        guard count > 0 else { return }
        // Unsafe: a span over the caller's bytes, used only during the call.
        update(unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: start, count: count)))
    }

    /// Copies the `count` bytes at `source` to `destination` and adds them to the hash: a block decoded apart (the LZ4
    /// frame format's window) read once as it's delivered, not once more for its checksum.
    ///
    /// In 16 KiB pieces, each copied (`memmove`) and then hashed from the copy, still in the cache: one rounds loop for
    /// every caller, which LLVM keeps scalar (see ``rounds(_:_:)``).
    @unsafe
    package mutating func copyAndUpdate(from source: UnsafeRawPointer, to destination: UnsafeMutableRawPointer, count: Int) {
        // Unsafe: reads below `count` at `source`, writes below `count` at `destination` (the caller's bounds).
        var done = 0
        while done < count {
            let piece = min(16 << 10, count &- done)
            unsafe (destination + done).copyMemory(from: source + done, byteCount: piece)
            unsafe update(destination + done, count: piece)
            done &+= piece
        }
    }

    /// The hash of everything added so far. Adding more afterwards continues the same hash.
    package var digest: UInt32 {
        let hash = reachedStripe ? Self.converge(lanes) : seed &+ Self.prime5
        return Self.finish(hash &+ length, buffer.span.bytes.extracting(0..<bufferedCount))
    }
}

private extension UInt32 {
    @inline(__always)
    func rotatedLeft(by count: UInt32) -> UInt32 {
        (self &<< count) | (self &>> (32 &- count))
    }
}
