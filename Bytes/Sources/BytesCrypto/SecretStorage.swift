// Where secrets are kept so that they go when their owner does, and what clears the copies nobody wrote.

/// A secret value kept in place, in whatever has this as a stored property, and cleared when that goes: for a cipher's or a connection's keys, in a
/// noncopyable structure, whose own `deinit` can't change what it holds.
///
/// ```swift
/// struct Reader: ~Copyable {
///     var decryptor = SecretCell<AES.CBCDecryptor?>(nil)
///
///     mutating func begin(_ key: RawSpan, _ iv: RawSpan) { decryptor.value = AES.CBCDecryptor(key: key, iv: iv) }
///     mutating func end() { decryptor.clear() }
/// } // Cleared here too, whichever way the reader goes.
/// ```
///
/// It allocates nothing, and ``value`` is read and changed where it is. Assigning a value writes over the last one; assigning `nil` may leave the bytes and
/// change only what says there's a value: use ``clear()`` for that.
///
/// Moving it copies the bytes, and what it was moved from isn't cleared: make it where it stays. For a secret with several owners, or one that has to
/// move, use ``SecretBox``. A structure that holds one mustn't have a `deinit` of its own, nor may what holds that structure: without optimization, the value is moved
/// to be given to it, and what's cleared is the other copy. (What the `deinit` would do can be done by another field's.)
/// And `Value` mustn't be `internal` if another module destroys the owner: its optimized code names the type, and doesn't link (Swift 6.4.4). `package` will do.
@frozen @safe @_rawLayout(like: Value)
public struct SecretCell<Value: BitwiseCopyable & Sendable>: ~Copyable, @unchecked Sendable {
    // @unchecked: the storage is this value's own, changed only through `mutating` access, and the value is `Sendable`.

    /// Where the value is.
    @export(implementation) @inline(__always)
    var address: UnsafeMutablePointer<Value> {
        // Unsafe: the address of this value's own storage, which outlives the closure. Safe: a type with a raw layout is never copied to have its address
        // taken; it's used only while `self` is borrowed or changed, by the accessors here.
        withUnsafePointer(to: self) { pointer in unsafe UnsafeMutableRawPointer(mutating: pointer).assumingMemoryBound(to: Value.self) }
    }

    /// Keeps `value`.
    ///
    /// - Parameter value: The secret. The caller's copy is the caller's to clear.
    @export(implementation) @inline(__always)
    public init(_ value: Value) {
        // Unsafe: storage for one `Value`, not initialized yet.
        unsafe address.initialize(to: value)
    }

    @export(implementation)
    deinit {
        // Unsafe: the storage, initialized since `init`, and not read again. Safe: plain bytes, with nothing to destroy.
        unsafe secureZero(&address.pointee)
    }

    /// The value, read and changed in place.
    @export(implementation)
    public var value: Value {
        @inline(__always) unsafeAddress {
            // Unsafe: initialized since `init`, and `self` is borrowed for as long as it's read.
            unsafe UnsafePointer(address)
        }
        @inline(__always) unsafeMutableAddress {
            // Unsafe: as above, and `self` is this access's alone.
            unsafe address
        }
    }

    /// Clears the value: all its bytes are 0, which its type must have a use for, or nobody read it again.
    @export(implementation)
    public mutating func clear() { secureZero(&value) }

    /// Clears the value, and has none.
    @export(implementation)
    public mutating func clear() where Value: ExpressibleByNilLiteral {
        secureZero(&value)
        // (An optional of all zeros is a value of all zeros, not nil.)
        value = nil
    }
}

/// A secret value on the heap, shared by its copies and cleared when the last one goes: for a key in a type that's copied freely, such as a private key.
///
/// ```swift
/// public struct PrivateKey: Sendable {
///     let secret: SecretBox<Scalar>
/// }
/// ```
///
/// It can't be changed. One allocation; for bytes whose number isn't known beforehand there's ``SecretBytes``.
@safe
public final class SecretBox<Value: BitwiseCopyable & Sendable>: @unchecked Sendable {
    // @unchecked: `storage` is written in `init` and in `deinit`, when there's no other reference.
    @export(implementation) final var storage: Value

    /// Keeps `value`.
    ///
    /// - Parameter value: The secret. The caller's copy is the caller's to clear.
    @export(implementation)
    public init(_ value: Value) { storage = value }

    @export(implementation)
    deinit { secureZero(&storage) }

    /// The value, read in place.
    @export(implementation)
    public final var value: Value {
        @inline(__always) _read { yield storage }
    }
}

/// Clears the stack below the caller: what functions that have returned kept there, copies of secrets the compiler made among them.
///
/// A key returned from a function, passed to another, or kept over a call is copied to a stack frame as the compiler sees fit, and nothing written in Swift
/// can name that copy. When the function returns its frame stays as it was, until something else happens to be written over it.
///
/// What's in the caller's own frame isn't reached: call it from outside of what handled the secret, or use ``erasingDeadStack(depth:_:)``.
///
/// - Parameter depth: How many bytes, at least: 16 KB, the default, is more than any operation of this module's needs; a TLS handshake's steps go down to 40 KB.
///   There must be that much stack left.
@inline(never)
public func eraseDeadStack(depth: Int = 1 << 14) {
    // What's further down first, from another frame below this one. (Then this one's room, so that it isn't a tail call, which would come back to it.)
    if depth > 1 << 14 { eraseDeadStack(depth: depth &- (1 << 14)) }
    // The room is written once, by a store the optimizer has to keep. (An array of zeros given to `secureZero` was written twice.)
    let room = InlineArray<1024, SIMD16<UInt8>> { output in
        // Unsafe: the array's own memory. Safe: used within the closure, all of it written, and zeros are vectors.
        unsafe output.withUnsafeMutableBufferPointer { buffer, count in
            unsafe secureZero(UnsafeMutableRawBufferPointer(buffer))
            count = buffer.count
        }
    }
    _ = room
}

/// Calls `body`, then clears the stack it used, also when it throws: for an operation on a secret, as its outermost call.
///
/// ```swift
/// public func sharedSecret(with peer: PublicKey) -> SharedSecret {
///     erasingDeadStack { product(scalar, peer.point) }
/// }
/// ```
///
/// It takes about 0.4 µs: right for a signature or a handshake, too much for a message authentication code. See ``eraseDeadStack(depth:)`` for why.
///
/// - Parameters:
///   - depth: How much stack `body` may have used, in bytes, as for ``eraseDeadStack(depth:)``.
///   - body: What handles the secret.
/// - Returns: What `body` returns.
/// - Throws: What `body` throws.
@export(implementation) @inline(__always)
public func erasingDeadStack<Result: ~Copyable, Failure: Error>(
    depth: Int = 1 << 14, _ body: () throws(Failure) -> Result
) throws(Failure) -> Result {
    defer { eraseDeadStack(depth: depth) }
    return try inItsOwnFrame(body)
}

/// Clears the dead stack when it goes, as the last field of something that handled secrets all its life: sealing and opening leave copies of the keys that aren't worth
/// clearing each time. A field, since what holds a ``SecretCell`` can't have a `deinit`.
package struct DeadStackEraser: ~Copyable, Sendable {
    package init() {}

    deinit { eraseDeadStack() }
}

/// `body`'s frame, and those of what's inlined into it, are below the caller's.
@export(implementation) @inline(never)
func inItsOwnFrame<Result: ~Copyable, Failure: Error>(_ body: () throws(Failure) -> Result) throws(Failure) -> Result { try body() }
