internal import Bytes
#if canImport(Darwin)
internal import Darwin
#elseif canImport(Glibc)
internal import Glibc
#elseif canImport(Musl)
internal import Musl
#endif

/// A secret's bytes on the heap, cleared before their memory is freed: for the rare secret something keeps for a
/// long time, such as the private key an archive holds while it's open.
///
/// ```swift
/// let key = privateKey.withRawRepresentation { SecretBytes(copying: $0) }
/// key.withBytes { scalar in … }
/// ```
///
/// Immutable: copies share the storage, cleared when the last one goes. Short-lived secrets (cipher states, TLS's
/// traffic secrets, HPKE's contexts) stay inline in their values instead: putting them here would allocate per
/// message or handshake. Clearing covers this copy (and an array handed over with ``init(clearing:)``); `String`s
/// can't be cleared, so a secret read as text (PEM) leaves that text to the allocator.
@safe
public final class SecretBytes: @unchecked Sendable {
    // @unchecked: `storage` is allocated and initialized in `init`, never written after that, and cleared and freed in
    // `deinit`, when no other reference can read it.
    private let storage: UnsafeMutableRawBufferPointer

    /// A copy of `bytes`.
    ///
    /// - Parameter bytes: The secret.
    public init(copying bytes: RawSpan) {
        // At least one byte: an empty allocation's base address is unspecified.
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(bytes.byteCount, 1), alignment: 16)
        // Unsafe: `buffer` was just allocated with room for `bytes`; the source is read only within the closure. (A bulk
        // copy into raw memory, not a value read: SE-0525's `bitCast` and `RawSpan` loads don't replace it.)
        bytes.withUnsafeBytes { source in unsafe buffer.copyMemory(from: source) }
        // Unsafe: the slice is within the allocation.
        unsafe storage = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<bytes.byteCount])
    }

    deinit {
        // Unsafe: the allocation `init` made (its base address is `storage`'s, its size at least one byte); nothing
        // else references it once the last reference to `self` is gone.
        let allocation = unsafe UnsafeMutableRawBufferPointer(start: storage.baseAddress, count: max(storage.count, 1))
        unsafe secureZero(allocation)
        unsafe allocation.deallocate()
    }

    /// Moves `bytes` here: copies them, then clears the array (its storage, where the secret was, before it's freed).
    ///
    /// - Parameter bytes: The secret; empty afterwards.
    public convenience init(clearing bytes: inout [UInt8]) {
        self.init(copying: bytes.span.bytes)
        secureZero(&bytes)
        bytes = []
    }

    /// The secret's length.
    public var byteCount: Int {
        // Unsafe: reads only the buffer's length.
        unsafe storage.count
    }

    /// Calls `body` with the secret's bytes.
    ///
    /// - Parameter body: What reads the secret; the span is valid only during the call.
    /// - Returns: What `body` returns.
    /// - Throws: What `body` throws.
    public func withBytes<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        // Unsafe: `storage` is initialized and immutable, and lives as long as `self`, which is kept alive until `body`
        // returns; the span doesn't escape `body`.
        try withExtendedLifetime(self) { () throws(E) -> R in
            let bytes = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(storage))
            return try body(bytes)
        }
    }
}

extension SecretBytes: Equatable {
    /// Whether two secrets are the same: in constant time, but for their lengths.
    public static func ==(a: SecretBytes, b: SecretBytes) -> Bool {
        if a === b { return true }
        return a.withBytes { a in b.withBytes { b in constantTimeEquals(a, b) } }
    }
}

/// Clears `buffer` with a store the optimizer can't drop: clearing memory about to be freed or go out of scope is a
/// dead store, so it goes through `memset_s` (C11, K.3.7.4.1) on Darwin and `explicit_bzero` with glibc.
@unsafe
func secureZero(_ buffer: UnsafeMutableRawBufferPointer) {
    // Unsafe: `isEmpty` reads only the buffer's length.
    guard let base = buffer.baseAddress, unsafe !buffer.isEmpty else { return }
    #if canImport(Darwin)
    _ = unsafe memset_s(base, buffer.count, 0, buffer.count)
    #elseif canImport(Glibc) || canImport(Musl)
    unsafe explicit_bzero(base, buffer.count)
    #else
    // No guaranteed form here (only Apple platforms are declared): an ordinary store, which the optimizer may drop.
    unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0)
    #endif
}

/// Clears an array's bytes (a secret about to be dropped) with a store the optimizer can't drop: `memset_s` on Darwin,
/// `explicit_bzero` elsewhere.
///
/// - Parameter bytes: The array; its count stays, every byte becomes 0.
public func secureZero(_ bytes: inout [UInt8]) {
    var raw = bytes.mutableBytes
    secureZero(&raw)
}

/// Clears `bytes` with a store the optimizer can't drop: `memset_s` on Apple platforms, `explicit_bzero` elsewhere.
/// For fixed-size intermediates (an `InlineArray`'s bytes, a stack buffer) the array form doesn't reach.
///
/// - Parameter bytes: The bytes to clear; every one becomes 0.
public func secureZero(_ bytes: inout MutableRawSpan) {
    // Unsafe: the pointer is used only within the closure, over the span's own bytes. (`memset_s` takes a pointer: no
    // safe span form reaches it.)
    bytes.withUnsafeMutableBytes { buffer in unsafe secureZero(buffer) }
}

/// Clears a plain value's bytes in place (an `InlineArray` of a secret, a hash's state, a key schedule) with a store the
/// optimizer can't drop: `memset_s` on Apple platforms, `explicit_bzero` elsewhere.
///
/// It reaches this copy only. A copy made when the value was returned, passed on, or kept in a register stays wherever it was.
///
/// - Parameter value: The value; all its bytes become 0, which its type must have a use for, or nobody read it again.
@export(implementation)
public func secureZero<Value: BitwiseCopyable>(_ value: inout Value) {
    withUnsafeMutableBytes(of: &value) { buffer in
        // Unsafe: a span over the value's own bytes, which live through this closure, and which the span doesn't leave. The
        // type is bitwise copyable: no reference among them.
        var bytes = unsafe MutableRawSpan(_unsafeBytes: buffer)
        secureZero(&bytes)
    }
}

/// Clears an array's elements (UTF-16 units, round keys) with a store the optimizer can't drop.
///
/// - Parameter elements: The array; its count stays.
@export(implementation)
public func secureZero<Element: BitwiseCopyable>(_ elements: inout [Element]) {
    elements.withUnsafeMutableBytes { buffer in
        // Unsafe: a span over the array's own elements, which live through this closure, and which the span doesn't leave.
        // They're bitwise copyable: no reference among them.
        var bytes = unsafe MutableRawSpan(_unsafeBytes: buffer)
        secureZero(&bytes)
    }
}

/// A password as archive formats' key derivations take it: UTF-16 code units, or their little-endian bytes (7-Zip's
/// 7zAES, RAR 2.9–4.x). Characters past the Basic Multilingual Plane are surrogate pairs.
///
/// ```swift
/// let sevenZip = PasswordEncoding.utf16LittleEndian(password)
/// let rar3 = PasswordEncoding.utf16LittleEndian(password, maximumUnitCount: 127) // WinRAR's limit
/// ```
public enum PasswordEncoding {
    /// The password's UTF-16 code units, at most `maximumUnitCount` of them; a surrogate pair the limit would cut is
    /// dropped whole, so the result is always whole characters (RAR's rule: WinRAR counts its limit in UTF-16 units).
    ///
    /// - Parameters:
    ///   - password: The password.
    ///   - maximumUnitCount: The most units kept; not negative. No limit by default.
    /// - Returns: The units, in order.
    public static func utf16Units(_ password: String, maximumUnitCount: Int = .max) -> [UInt16] {
        Array(limitedUnits(password, maximumUnitCount))
    }

    /// The password's UTF-16LE bytes: two per code unit, low byte first, at most `maximumUnitCount` units (a
    /// surrogate pair the limit would cut is dropped whole, as ``utf16Units(_:maximumUnitCount:)`` does).
    ///
    /// - Parameters:
    ///   - password: The password.
    ///   - maximumUnitCount: The most units kept; not negative. No limit by default.
    /// - Returns: Twice as many bytes as units kept.
    public static func utf16LittleEndian(_ password: String, maximumUnitCount: Int = .max) -> [UInt8] {
        let units = limitedUnits(password, maximumUnitCount)
        var bytes: [UInt8] = []
        // Reserved once from the count, so the array never reallocates and leaves no uncleared copy of the bytes.
        bytes.reserveCapacity(units.count &* 2)
        for unit in units {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit &>> 8))
        }
        return bytes
    }

    /// The first `maximumUnitCount` units, less a lead surrogate whose trail the limit cut off (a `String`'s UTF-16
    /// has no unpaired surrogates, so a lead surrogate last before the string's end is always a cut pair).
    static func limitedUnits(_ password: String, _ maximumUnitCount: Int) -> Substring.UTF16View {
        precondition(maximumUnitCount >= 0, "A negative unit count")
        let units = password.utf16.prefix(maximumUnitCount)
        if units.endIndex != password.utf16.endIndex, let last = units.last, UTF16.isLeadSurrogate(last) {
            return units.dropLast()
        }
        return units
    }
}

/// The system's secure generator, as a value with a size. The standard library's has none, so the address that an `inout` of it hands over is
/// some other value's: ThreadSanitizer takes what's done with it for changes of that value, reports races that aren't there, and crashes.
package struct SystemGenerator: RandomNumberGenerator {
    private let size: UInt8 = 0

    package init() {}

    /// (Of a range that's all there is, which is the system's own next word: no generator of our own, whose address this is about.)
    @inlinable package mutating func next() -> UInt64 { .random(in: .min ... .max) }
}
