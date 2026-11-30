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
        // Unsafe: `buffer` was just allocated with room for `bytes`; the source is read only within the closure.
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
    public func withBytes<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        // Unsafe: `storage` is initialized and immutable, and lives as long as `self`, which is kept alive until `body`
        // returns; the span doesn't escape `body`.
        try withExtendedLifetime(self) { () throws(E) -> R in
            let bytes = unsafe RawSpan(_unsafeBytes: UnsafeRawBufferPointer(storage))
            return try body(bytes)
        }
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
    var span = bytes.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    secureZero(&raw)
}

/// Clears `bytes` with a store the optimizer can't drop (the buffer form's). Usable from inlinable code (HMAC's).
@usableFromInline
func secureZero(_ bytes: inout MutableRawSpan) {
    // Unsafe: the pointer is used only within the closure, over the span's own bytes.
    bytes.withUnsafeMutableBytes { buffer in unsafe secureZero(buffer) }
}
