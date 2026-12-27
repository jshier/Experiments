// Internal, though inlinable wrappers use it: the compiler does not count `Builtin` uses toward an import's access. (`Builtin.loadRaw` needs no alignment: `UnsafeRawPointer.loadUnaligned` is made of it.)
internal import Builtin

/// A span whose loads aren't checked, and are always inlined, however large the function that has them.
///
/// `RawSpan`'s own unchecked loads are functions that the compiler inlines while the caller is small: in a parser's loop of a few hundred lines they stayed calls (34 of them in one
/// function, Swift 6.4), at several times the cost of the loop itself. These are transparent: a load is a load in any function.
///
/// Every load is `unsafe`: the caller has checked its place.
@safe @frozen public struct UncheckedRawSpan: ~Escapable, BitwiseCopyable {
    @usableFromInline let start: UnsafeRawPointer

    /// How many bytes there are.
    public let byteCount: Int

    /// The bytes of a span.
    @inlinable @inline(always) @_lifetime(copy span)
    public init(_ span: RawSpan) {
        // Unsafe: the span's address, kept beyond the closure. Safe: this can't outlive what the span can't. (An empty span may have none: then nothing can be loaded.)
        let start = unsafe span.withUnsafeBytes { $0.baseAddress } ?? UnsafeRawPointer(bitPattern: 1).unsafelyUnwrapped
        self = unsafe _overrideLifetime(UncheckedRawSpan(start: start, byteCount: span.byteCount), copying: span)
    }

    @unsafe @inlinable @inline(always) @_lifetime(immortal)
    init(start: UnsafeRawPointer, byteCount: Int) {
        unsafe self.start = start
        self.byteCount = byteCount
    }

    /// The bytes as a span.
    @inlinable
    public var span: RawSpan {
        @inline(always) @_lifetime(copy self) get {
            // Unsafe: a span from an address. Safe: it's the one this was made from.
            unsafe _overrideLifetime(RawSpan(_unsafeStart: start, byteCount: byteCount), copying: self)
        }
    }

    // Unsafe, all of them: loads that aren't checked. The callers have checked, as their documentation asks.

    /// The byte at `offset`, which has to be in the span.
    @unsafe @_transparent
    public func byte(at offset: Int) -> UInt8 {
        var value = UInt8()
        value._value = unsafe Builtin.loadRaw((start + offset)._rawValue)
        return value
    }

    /// Four bytes from `offset` on, the first one lowest. All of them have to be in the span.
    @unsafe @_transparent
    public func fourBytes(at offset: Int) -> UInt32 {
        var value = UInt32()
        value._value = unsafe Builtin.loadRaw((start + offset)._rawValue)
        return value.littleEndian
    }

    /// Eight bytes from `offset` on, the first one lowest. All of them have to be in the span.
    @unsafe @_transparent
    public func eightBytes(at offset: Int) -> UInt64 {
        var value = UInt64()
        value._value = unsafe Builtin.loadRaw((start + offset)._rawValue)
        return value.littleEndian
    }

    /// Sixteen bytes from `offset` on. All of them have to be in the span.
    @unsafe @_transparent
    public func sixteenBytes(at offset: Int) -> SIMD16<UInt8> {
        var storage = UInt8.SIMD16Storage()
        storage._value = unsafe Builtin.loadRaw((start + offset)._rawValue)
        var bytes = SIMD16<UInt8>()
        bytes._storage = storage
        return bytes
    }
}
