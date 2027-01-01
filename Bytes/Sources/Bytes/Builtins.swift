// Internal, though inlinable wrappers use it: the compiler doesn't count `Builtin` uses toward an import's access.
internal import Builtin

// Thin wrappers over compiler builtins, for hints the standard library doesn't expose publicly.
// Each one is checked against the generated assembly and the benchmarks; see Benchmarks/RESULTS.md.

/// Tells the optimizer `condition` is almost always true (branch weight), keeping the slow path out of line.
///
/// Public: the codecs in `BytesCompression` (a package of its own) use it too.
///
/// - Parameter condition: The condition to test.
/// - Returns: `condition`.
@_transparent
public func likely(_ condition: Bool) -> Bool {
    Bool(Builtin.int_expect_Int1(condition._value, true._value))
}

/// Tells the optimizer `condition` is almost always false.
///
/// - Parameter condition: The condition to test.
/// - Returns: `condition`.
@_transparent
public func unlikely(_ condition: Bool) -> Bool {
    Bool(Builtin.int_expect_Int1(condition._value, false._value))
}

/// Tells the optimizer `condition` holds, so it can drop checks and masks that would only matter otherwise.
/// Unchecked: if `condition` is false, behavior is undefined. Use only for invariants the type maintains.
///
/// - Parameter condition: The condition that always holds.
@unsafe @usableFromInline @_transparent
func assume(_ condition: Bool) {
    _ = Builtin.assume_Int1(condition._value)
}

// MARK: - Vector narrowing

extension SIMD8 where Scalar == UInt16 {
    /// Each lane's low byte: one `xtn` (or `shrn`, after a shift). Not `SIMD8<UInt8>(truncatingIfNeeded:)`: that
    /// generic conversion is inlined only while its module has few callers, and stayed a call in LZBITMAP's
    /// decoder once the LZFSE and LZVN encoders used it too (12–15% more instructions). Picking the even bytes
    /// instead was merged by LLVM with the neighboring operations into lane moves.
    @inlinable @_transparent
    var _lowBytes: SIMD8<UInt8> {
        var storage = UInt8.SIMD8Storage()
        storage._value = Builtin.trunc_Vec8xInt16_Vec8xInt8(_storage._value)
        var result = SIMD8<UInt8>()
        result._storage = storage
        return result
    }
}

// MARK: - Bit reversal

// Reversing bits is common in decoders: DEFLATE stores Huffman codes most significant bit first in a stream
// read least significant bit first, and reflected CRCs process bits in the other order. The standard
// library has no operation for it; LLVM's `bitreverse` is one instruction (`rbit`) on ARM.

public extension UInt8 {
    /// The bits in reverse order: bit 0 becomes bit 7.
    @inlinable @_transparent
    var bitReversed: UInt8 { UInt8(Builtin.int_bitreverse_Int8(_value)) }
}

public extension UInt16 {
    /// The bits in reverse order: bit 0 becomes bit 15.
    @inlinable @_transparent
    var bitReversed: UInt16 { UInt16(Builtin.int_bitreverse_Int16(_value)) }
}

public extension UInt32 {
    /// The bits in reverse order: bit 0 becomes bit 31.
    @inlinable @_transparent
    var bitReversed: UInt32 { UInt32(Builtin.int_bitreverse_Int32(_value)) }
}

public extension UInt64 {
    /// The bits in reverse order: bit 0 becomes bit 63.
    @inlinable @_transparent
    var bitReversed: UInt64 { UInt64(Builtin.int_bitreverse_Int64(_value)) }
}

public extension Bits {
    /// The `width` bits in reverse order: bit 0 becomes bit `width - 1`.
    @export(implementation)
    var bitReversed: Self { Self(_unchecked: rawValue.bitReversed &>> UInt8(8 &- width)) }
}

// MARK: - Rotation

// Hashes and ciphers rotate words (SHA, BLAKE2, XXH, ChaCha20, the legacy archive ciphers); the standard library has
// no rotate. Masking shifts make any count work (taken modulo the width) and compile to one `ror` on ARM (a rotate left
// is a rotate right by the width minus the count). Unsigned only: a signed `&>>` copies the sign bit in.

public extension FixedWidthInteger where Self: UnsignedInteger {
    /// The value rotated left by `count` bits: bits shifted out at the top come back in at the bottom.
    ///
    /// ```swift
    /// let mixed = (state &+ input &* prime2).rotatedLeft(by: 13) &* prime1
    /// ```
    ///
    /// - Parameter count: The bits to rotate by, taken modulo `bitWidth`.
    /// - Returns: The rotated value.
    @export(implementation) @inline(__always)
    func rotatedLeft(by count: Int) -> Self { self &<< count | self &>> (Self.bitWidth &- count) }

    /// The value rotated right by `count` bits: bits shifted out at the bottom come back in at the top.
    ///
    /// - Parameter count: The bits to rotate by, taken modulo `bitWidth`.
    /// - Returns: The rotated value.
    @export(implementation) @inline(__always)
    func rotatedRight(by count: Int) -> Self { self &>> count | self &<< (Self.bitWidth &- count) }
}

public extension FixedWidthInteger {
    /// The sum, or the nearest representable value when it overflows: `.max` past the top, `.min` past the bottom (for
    /// sizes and totals from hostile input that mustn't wrap or trap).
    ///
    /// - Parameter other: The value to add.
    /// - Returns: `self + other`, clamped to the type's range.
    @export(implementation) @inline(__always)
    func addingSaturating(_ other: Self) -> Self {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? (other > 0 ? .max : .min) : sum
    }
}

// MARK: - Arrays made in place

public extension Array {
    /// Creates an array of exactly `count` elements, each made where it stays.
    ///
    /// ```swift
    /// let values = [JSONValue](exactCount: count) { index in value(at: index) }
    /// ```
    ///
    /// One allocation, without room to spare, and no check for each element. `init(unsafeUninitializedCapacity:initializingWith:)` allocates through code that isn't specialized
    /// (Swift 6.4): it looks up the storage's metadata, and asks the allocator how much more it gave, each time. For small arrays that's more than the allocation itself. This one
    /// allocates as an array literal does.
    ///
    /// - Parameters:
    ///   - count: How many elements there are.
    ///   - element: Makes the element at an index; called once for each, in order.
    /// - Precondition: `count` isn't negative.
    @export(implementation) @inline(__always)
    init(exactCount count: Int, element: (Int) -> Element) {
        precondition(count >= 0, "A negative count")
        guard count > 0 else {
            self = []
            return
        }
        // Unsafe: an array whose elements aren't there yet. Safe: all of them are stored before it's seen by anyone, and nothing can be thrown on the way.
        let (array, pointer): ([Element], _) = _allocateUninitializedArray(count._builtinWordValue)
        let elements = unsafe UnsafeMutablePointer<Element>(pointer)
        for index in 0..<count { unsafe (elements + index).initialize(to: element(index)) }
        self = array
    }
}

/// Asks for the cache line at `address`, to read and write it (`prfm pstl1keep`). Accesses nothing.
@_alwaysEmitIntoClient @inline(__always)
func _prefetchForWriting(_ address: UnsafeRawPointer) {
    Builtin.int_prefetch_RawPointer(address._rawValue, Int32(1)._value, Int32(3)._value, Int32(1)._value)
}
