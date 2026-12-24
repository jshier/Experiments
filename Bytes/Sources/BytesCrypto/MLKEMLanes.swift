import Bytes
#if HardwareCrypto && arch(arm64) && !Portable
internal import CBytesCrypto
#endif

// What ML-KEM's arithmetic is written in: eight coefficients in a vector, the instructions Swift has no name for, and views of
// the memory polynomials are in.

/// Eight coefficients modulo 3329.
package typealias MLKEMLanes = SIMD8<Int16>

extension SIMD8<Int16> {
    /// q, ML-KEM's modulus, in every lane.
    @inline(__always)
    static var modulus: Self { Self(repeating: 3329) }

    /// self · `constant` modulo q, between −q and q for any self: Barrett's multiplication (Becker et al., "Neon NTT", 2021).
    /// `twin` is round(2¹⁵ `constant` / q), so the high half of its product is the quotient, off by one at most, and the low
    /// halves of what remains are all of it.
    @inline(__always)
    func times(_ constant: Self, twin: Self) -> Self {
        self &* constant &- roundedHighProduct(twin) &* .modulus
    }

    @inline(__always)
    func times(_ constant: Int16, twin: Int16) -> Self {
        times(Self(repeating: constant), twin: Self(repeating: twin))
    }

    /// self modulo q, between −0.67q and 0.67q for any self: ten 2¹⁵ths are nearly 1/q.
    @inline(__always)
    var reduced: Self { self &- roundedHighProduct(Self(repeating: 10)) &* .modulus }

    /// Lanes above −q and below q, made 0 or more.
    @inline(__always)
    var nonnegative: Self { self &+ (self &>> 15) & .modulus }

    #if HardwareCrypto && arch(arm64) && !Portable
    /// −1 in the lanes where self is the greater, else 0.
    @inline(__always)
    func isGreater(than other: Self) -> Self { bytes_cmgt_16(self, other) }
    /// round(2 · self · other / 2¹⁶).
    @inline(__always)
    func roundedHighProduct(_ other: Self) -> Self { bytes_sqrdmulh(self, other) }
    /// 2 · self · other / 2¹⁶, rounded down.
    @inline(__always)
    func highProduct(_ other: Self) -> Self { bytes_sqdmulh(self, other) }
    @inline(__always)
    func evenLanes(_ other: Self) -> Self { bytes_uzp1_16(self, other) }
    @inline(__always)
    func oddLanes(_ other: Self) -> Self { bytes_uzp2_16(self, other) }
    @inline(__always)
    func zippedLow(_ other: Self) -> Self { bytes_zip1_16(self, other) }
    @inline(__always)
    func zippedHigh(_ other: Self) -> Self { bytes_zip2_16(self, other) }
    /// The even 32-bit pairs of both, alternately; the odd ones; the same of 64-bit halves.
    @inline(__always)
    func evenPairs(_ other: Self) -> Self { bytes_trn1_32(self, other) }
    @inline(__always)
    func oddPairs(_ other: Self) -> Self { bytes_trn2_32(self, other) }
    @inline(__always)
    func lowHalves(_ other: Self) -> Self { bytes_trn1_64(self, other) }
    @inline(__always)
    func highHalves(_ other: Self) -> Self { bytes_trn2_64(self, other) }
    @inline(__always)
    var sum: UInt16 { bytes_addv_16(self) }
    #else
    // (No two lanes compared are 2¹⁵ apart.)
    @inline(__always)
    func isGreater(than other: Self) -> Self { (other &- self) &>> 15 }
    @inline(__always)
    private func map(_ other: Self, _ body: (Int32, Int32) -> Int32) -> Self {
        var result = Self()
        for lane in 0..<8 {
            result[lane] = Int16(truncatingIfNeeded: body(Int32(self[lane]), Int32(other[lane])))
        }
        return result
    }

    // (No lane is ever −2¹⁵ in both, the one product the instructions saturate.)
    @inline(__always)
    func roundedHighProduct(_ other: Self) -> Self { map(other) { ($0 &* $1 &+ 1 &<< 14) &>> 15 } }
    @inline(__always)
    func highProduct(_ other: Self) -> Self { map(other) { ($0 &* $1) &>> 15 } }
    @inline(__always)
    func evenLanes(_ other: Self) -> Self { Self(lowHalf: evenHalf, highHalf: other.evenHalf) }
    @inline(__always)
    func oddLanes(_ other: Self) -> Self { Self(lowHalf: oddHalf, highHalf: other.oddHalf) }
    @inline(__always)
    func zippedLow(_ other: Self) -> Self { Self(even: lowHalf, odd: other.lowHalf) }
    @inline(__always)
    func zippedHigh(_ other: Self) -> Self { Self(even: highHalf, odd: other.highHalf) }
    @inline(__always)
    private func pairs(_ other: Self, _ even: (SIMD4<Int32>, SIMD4<Int32>) -> SIMD4<Int32>) -> Self {
        bitCast(even(bitCast(self, to: SIMD4<Int32>.self), bitCast(other, to: SIMD4<Int32>.self)), to: Self.self)
    }

    @inline(__always)
    func evenPairs(_ other: Self) -> Self { pairs(other) { SIMD4(even: $0.evenHalf, odd: $1.evenHalf) } }
    @inline(__always)
    func oddPairs(_ other: Self) -> Self { pairs(other) { SIMD4(even: $0.oddHalf, odd: $1.oddHalf) } }
    @inline(__always)
    func lowHalves(_ other: Self) -> Self { Self(lowHalf: lowHalf, highHalf: other.lowHalf) }
    @inline(__always)
    func highHalves(_ other: Self) -> Self { Self(lowHalf: highHalf, highHalf: other.highHalf) }
    @inline(__always)
    var sum: UInt16 { UInt16(truncatingIfNeeded: wrappedSum()) }
    #endif
}

/// Byte i is byte `indices[i]` of `table`, or 0 past its 16. Constant-time in both: an instruction, or without it every
/// byte of the table read for each.
@inline(__always)
func mlkemLookup(_ table: SIMD16<UInt8>, _ indices: SIMD16<UInt8>) -> SIMD16<UInt8> {
    #if HardwareCrypto && arch(arm64) && !Portable
    return bytes_crypto_tbl(table, indices)
    #else
    var result = SIMD16<UInt8>()
    for lane in 0..<16 {
        result.replace(with: SIMD16(repeating: table[lane]), where: indices .== SIMD16(repeating: UInt8(lane)))
    }
    return result
    #endif
}

/// Eight sums of products, 32 bits each: what a matrix's row times a vector adds up in before the one reduction.
struct MLKEMAccumulator {
    var low, high: SIMD4<Int32>

    @inline(__always)
    init(_ a: MLKEMLanes, _ b: MLKEMLanes) {
        #if HardwareCrypto && arch(arm64) && !Portable
        low = bytes_smull_low(a, b)
        high = bytes_smull_high(a, b)
        #else
        low = SIMD4(truncatingIfNeeded: a.lowHalf) &* SIMD4(truncatingIfNeeded: b.lowHalf)
        high = SIMD4(truncatingIfNeeded: a.highHalf) &* SIMD4(truncatingIfNeeded: b.highHalf)
        #endif
    }

    @inline(__always)
    mutating func add(_ a: MLKEMLanes, times b: MLKEMLanes) {
        #if HardwareCrypto && arch(arm64) && !Portable
        low = bytes_smlal_low(low, a, b)
        high = bytes_smlal_high(high, a, b)
        #else
        let product = MLKEMAccumulator(a, b)
        low &+= product.low
        high &+= product.high
        #endif
    }

    /// The sums divided by 2¹⁶ modulo q (Montgomery's reduction): between −q and q while they're below 2¹⁵q.
    @inline(__always)
    var reduced: MLKEMLanes {
        // 3327 is −1/q modulo 2¹⁶: adding this multiple of q clears the low halves.
        let quotient = bitCast(low, to: MLKEMLanes.self).evenLanes(bitCast(high, to: MLKEMLanes.self)) &* MLKEMLanes(repeating: 3327)
        var sum = self
        sum.add(quotient, times: .modulus)
        return bitCast(sum.low, to: MLKEMLanes.self).oddLanes(bitCast(sum.high, to: MLKEMLanes.self))
    }
}

/// Vectors that are only read, by any number of threads at once: a private key's. Bounds as `MLKEMMemory`'s.
@safe
package struct MLKEMVectors {
    private let base: UnsafeRawPointer
    /// How many vectors there are.
    package let count: Int

    /// Unsafe: `base` has `count` initialized vectors of 16 bytes, aligned, that nothing writes as long as this is used.
    @unsafe @inline(__always)
    init(base: UnsafeRawPointer, count: Int) {
        unsafe self.base = base
        self.count = count
    }

    @inline(__always)
    package subscript(index: Int) -> MLKEMLanes {
        assert(index >= 0 && index < count)
        // Unsafe: within the vectors `init` was promised (the callers' constant bounds, asserted in debug).
        return unsafe base.load(fromByteOffset: 16 &* index, as: MLKEMLanes.self)
    }

    /// The vectors from `offset` on, `count` of them.
    @inline(__always)
    func part(_ offset: Int, _ count: Int) -> MLKEMVectors {
        assert(offset >= 0 && count >= 0 && offset &+ count <= self.count)
        // Unsafe: within this view's own vectors.
        return unsafe MLKEMVectors(base: base + 16 &* offset, count: count)
    }

    /// 64 bits of the vectors, as the hash takes them.
    @inline(__always)
    func word(_ index: Int) -> UInt64 {
        assert(index >= 0 && index < 2 &* count)
        // Unsafe: within the vectors, asserted above; any bytes are a number.
        return unsafe UInt64(littleEndian: base.load(fromByteOffset: 8 &* index, as: UInt64.self))
    }
}

/// Vectors of coefficients in memory, whose bounds are checked in debug builds only: the loops over them have constant
/// bounds, and a check for each vector is a sixth of their work.
@safe
package struct MLKEMMemory {
    private let base: UnsafeMutableRawPointer
    /// How many vectors there are.
    package let count: Int

    /// The same vectors, to be read.
    @inline(__always)
    package var vectors: MLKEMVectors {
        // Unsafe: what this view was promised holds for that one, whose user writes none of it through this one meanwhile.
        unsafe MLKEMVectors(base: UnsafeRawPointer(base), count: count)
    }

    /// Unsafe: `base` has `count` initialized vectors of 16 bytes, aligned, for as long as this is used.
    @unsafe @inline(__always)
    init(base: UnsafeMutableRawPointer, count: Int) {
        unsafe self.base = base
        self.count = count
    }

    @inline(__always)
    package subscript(index: Int) -> MLKEMLanes {
        get {
            assert(index >= 0 && index < count)
            // Unsafe: within the vectors `init` was promised (the callers' constant bounds, asserted in debug).
            return unsafe base.load(fromByteOffset: 16 &* index, as: MLKEMLanes.self)
        }
        nonmutating set {
            assert(index >= 0 && index < count)
            // Unsafe: as above.
            unsafe base.storeBytes(of: newValue, toByteOffset: 16 &* index, as: MLKEMLanes.self)
        }
    }

    /// The vectors from `offset` on, `count` of them.
    @inline(__always)
    package func part(_ offset: Int, _ count: Int) -> MLKEMMemory {
        assert(offset >= 0 && count >= 0 && offset &+ count <= self.count)
        // Unsafe: within this view's own vectors.
        return unsafe MLKEMMemory(base: base + 16 &* offset, count: count)
    }

    /// Polynomial `index`: 32 vectors.
    @inline(__always)
    package func polynomial(_ index: Int) -> MLKEMMemory { part(32 &* index, 32) }

    /// Writes 32 bytes, a seed's or a hash's, as two vectors from `index` on.
    @inline(__always)
    func store(_ words: SIMD4<UInt64>, at index: Int) {
        for word in 0..<4 {
            setWord(2 &* index &+ word, words[word])
        }
    }

    /// Writes 64 bits of the vectors, as a hash gives them.
    @inline(__always)
    func setWord(_ index: Int, _ word: UInt64) {
        assert(index >= 0 && index < 2 &* count)
        // Unsafe: within the vectors, asserted above.
        unsafe base.storeBytes(of: word.littleEndian, toByteOffset: 8 &* index, as: UInt64.self)
    }

    /// Eight lanes from any one on.
    @inline(__always)
    func loadUnaligned(atLane lane: Int) -> MLKEMLanes {
        assert(lane >= 0 && lane &+ 8 <= 8 &* count)
        // Unsafe: they are within this view's vectors, asserted above.
        return unsafe base.loadUnaligned(fromByteOffset: 2 &* lane, as: MLKEMLanes.self)
    }

    @inline(__always)
    func storeUnaligned(_ lanes: MLKEMLanes, atLane lane: Int) {
        assert(lane >= 0 && lane &+ 8 <= 8 &* count)
        // Unsafe: as above.
        unsafe base.storeBytes(of: lanes, toByteOffset: 2 &* lane, as: MLKEMLanes.self)
    }
}

/// Calls `body` with a view of `vectors`.
@inline(__always)
package func withMLKEMMemory<let count: Int, R>(_ vectors: inout InlineArray<count, MLKEMLanes>, _ body: (MLKEMMemory) -> R) -> R {
    var span = vectors.mutableSpan
    // Unsafe: the view covers the span's own elements and is used only within the closure.
    return span.withUnsafeMutableBufferPointer { buffer in
        unsafe body(MLKEMMemory(base: buffer.baseAddress!, count: buffer.count))
    }
}

/// Clears vectors that held a secret, with a store the optimizer keeps.
@inline(__always)
func secureZero<let count: Int>(_ vectors: inout InlineArray<count, MLKEMLanes>) {
    var span = vectors.mutableSpan
    // Unsafe: the span's own bytes, within the closure.
    span.withUnsafeMutableBufferPointer { unsafe secureZero(UnsafeMutableRawBufferPointer($0)) }
}

/// A table of constants read eight at a time, its bounds checked in debug builds only.
@safe
struct MLKEMTable {
    private let base: UnsafePointer<Int16>
    private let count: Int

    /// The vector at `index`.
    @inline(__always)
    subscript(index: Int) -> MLKEMLanes {
        assert(index >= 0 && 8 &* index &+ 8 <= count)
        // Unsafe: within the array the view was made of, asserted above.
        return unsafe UnsafeRawPointer(base).loadUnaligned(fromByteOffset: 16 &* index, as: MLKEMLanes.self)
    }

    /// Calls `body` with a view of `constants`.
    @inline(__always)
    static func with<R>(_ constants: [Int16], _ body: (MLKEMTable) -> R) -> R {
        // Unsafe: the view is used only within the closure, over the array's own elements.
        constants.withUnsafeBufferPointer { unsafe body(MLKEMTable(base: $0.baseAddress!, count: $0.count)) }
    }
}

extension MLKEMMemory {
    @inline(__always)
    func setLane(_ lane: Int, _ value: Int16) { self[lane &>> 3][lane & 7] = value }
}

/// `a`'s and `b`'s bytes in turn, of their low halves.
@inline(__always)
func mlkemZipLow(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
    #if HardwareCrypto && arch(arm64) && !Portable
    bytes_zip1_8(a, b)
    #else
    SIMD16(even: a.lowHalf, odd: b.lowHalf)
    #endif
}

/// The same of their high halves.
@inline(__always)
func mlkemZipHigh(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>) -> SIMD16<UInt8> {
    #if HardwareCrypto && arch(arm64) && !Portable
    bytes_zip2_8(a, b)
    #else
    SIMD16(even: a.highHalf, odd: b.highHalf)
    #endif
}

#if !(HardwareCrypto && arch(arm64) && !Portable)
// Two halves' lanes in turn. (The standard library has only the halves' setters.)
private extension SIMD16<UInt8> {
    @inline(__always)
    init(even: SIMD8<UInt8>, odd: SIMD8<UInt8>) {
        self.init()
        (evenHalf, oddHalf) = (even, odd)
    }
}

private extension SIMD8<Int16> {
    @inline(__always)
    init(even: SIMD4<Int16>, odd: SIMD4<Int16>) {
        self.init()
        (evenHalf, oddHalf) = (even, odd)
    }
}

private extension SIMD4<Int32> {
    @inline(__always)
    init(even: SIMD2<Int32>, odd: SIMD2<Int32>) {
        self.init()
        (evenHalf, oddHalf) = (even, odd)
    }
}
#endif
