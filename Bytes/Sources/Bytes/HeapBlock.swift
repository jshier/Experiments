/// A value on the heap until it's let go of: what a long-lived structure needs only for a while, such as a connection's handshake.
///
/// ```swift
/// struct Connection: ~Copyable {
///     var handshake = HeapBlock(Handshake())
///
///     mutating func finish() { handshake.release() } // 8 bytes from then on.
/// }
/// ```
///
/// The value is destroyed before its memory is freed, so one that clears its secrets has cleared them there. It stays where it is while the block's owner moves.
/// (The standard library's `UniqueBox` in an optional would be the same, but nothing in it can be read without a `switch`: Swift 6.4.)
@safe
package struct HeapBlock<Value: ~Copyable>: ~Copyable {
    /// The value's memory, this block's alone, or nil without one.
    @usableFromInline var address: UnsafeMutablePointer<Value>?

    /// No value.
    @inlinable package init() { unsafe address = nil }

    /// Moves `value` to the heap: one allocation.
    @inlinable package init(_ value: consuming Value) {
        // Unsafe: memory by its address. Safe: it's this block's alone, initialized here, and freed once, in `release()` or `deinit`.
        let memory = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        unsafe memory.initialize(to: value)
        unsafe address = memory
    }

    @inlinable deinit {
        guard let address = unsafe address else { return }
        // Unsafe: ends the value and frees its memory. Safe: it's there, and nobody else has it.
        unsafe address.deinitialize(count: 1)
        unsafe address.deallocate()
    }

    /// Whether there's no value.
    @inlinable package var isEmpty: Bool {
        @inline(__always) get { unsafe address == nil }
    }

    /// The value, read and changed in place.
    ///
    /// - Precondition: There's one.
    @inlinable package var value: Value {
        @inline(__always) unsafeAddress {
            // Unsafe: the value's memory. Safe: checked to be there, and it stays while `self` is borrowed.
            unsafe UnsafePointer(address!)
        }
        @inline(__always) unsafeMutableAddress {
            // Unsafe: as above, and `self` is this access's alone.
            unsafe address!
        }
    }

    /// The value's memory, or nothing without one: for tests that look for what's in it, while the block has it.
    package var memory: UnsafeRawBufferPointer {
        unsafe UnsafeRawBufferPointer(start: address, count: address == nil ? 0 : MemoryLayout<Value>.size)
    }

    /// Ends the value and frees its memory, if there's one.
    @inlinable package mutating func release() {
        guard let memory = unsafe address else { return }
        unsafe address = nil
        // Unsafe: as in `deinit`. Safe: the block has no value from here on.
        unsafe memory.deinitialize(count: 1)
        unsafe memory.deallocate()
    }
}

// @unchecked: the memory is the block's own, changed only through `mutating` access.
extension HeapBlock: @unchecked Sendable where Value: Sendable, Value: ~Copyable {}
