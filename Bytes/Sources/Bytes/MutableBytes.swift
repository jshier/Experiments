// `mutableSpan` gives the elements; what fills memory here takes bytes (`MutableRawSpan`), which took a variable for each of the two. One step instead, that compiles to the same.

public extension [UInt8] {
    /// The array's bytes, to change in place: `mutableSpan`'s, as `MutableRawSpan(mutating:)` has them.
    ///
    /// ```swift
    /// var bytes = nonce.mutableBytes
    /// cipher.fill(&bytes)
    /// ```
    @export(implementation)
    var mutableBytes: MutableRawSpan {
        @_lifetime(&self)
        @inline(__always) mutating get {
            // Unsafe: the spans' own dependences are cut, the second's on a variable that ends here. Safe: both are of memory `self` owns, and the result holds `self`'s
            // exclusive access for as long as it's there, as `mutableSpan` itself does.
            var elements = unsafe _overrideLifetime(mutableSpan, copying: ())
            let bytes = unsafe _overrideLifetime(MutableRawSpan(mutating: &elements), copying: ())
            return unsafe _overrideLifetime(bytes, mutating: &self)
        }
    }
}

public extension ContiguousArray<UInt8> {
    /// The array's bytes, to change in place: `mutableSpan`'s, as `MutableRawSpan(mutating:)` has them.
    ///
    /// ```swift
    /// var bytes = nonce.mutableBytes
    /// cipher.fill(&bytes)
    /// ```
    @export(implementation)
    var mutableBytes: MutableRawSpan {
        @_lifetime(&self)
        @inline(__always) mutating get {
            // Unsafe: the spans' own dependences are cut, the second's on a variable that ends here. Safe: both are of memory `self` owns, and the result holds `self`'s
            // exclusive access for as long as it's there, as `mutableSpan` itself does.
            var elements = unsafe _overrideLifetime(mutableSpan, copying: ())
            let bytes = unsafe _overrideLifetime(MutableRawSpan(mutating: &elements), copying: ())
            return unsafe _overrideLifetime(bytes, mutating: &self)
        }
    }
}

public extension ArraySlice<UInt8> {
    /// The slice's bytes, to change in place: `mutableSpan`'s, as `MutableRawSpan(mutating:)` has them.
    ///
    /// ```swift
    /// var bytes = nonce.mutableBytes
    /// cipher.fill(&bytes)
    /// ```
    @export(implementation)
    var mutableBytes: MutableRawSpan {
        @_lifetime(&self)
        @inline(__always) mutating get {
            // Unsafe: the spans' own dependences are cut, the second's on a variable that ends here. Safe: both are of memory `self` owns, and the result holds `self`'s
            // exclusive access for as long as it's there, as `mutableSpan` itself does.
            var elements = unsafe _overrideLifetime(mutableSpan, copying: ())
            let bytes = unsafe _overrideLifetime(MutableRawSpan(mutating: &elements), copying: ())
            return unsafe _overrideLifetime(bytes, mutating: &self)
        }
    }
}

public extension InlineArray where Element == UInt8 {
    /// The array's bytes, to change in place: `mutableSpan`'s, as `MutableRawSpan(mutating:)` has them.
    ///
    /// ```swift
    /// var bytes = nonce.mutableBytes
    /// cipher.fill(&bytes)
    /// ```
    @export(implementation)
    var mutableBytes: MutableRawSpan {
        @_lifetime(&self)
        @inline(__always) mutating get {
            // Unsafe: the spans' own dependences are cut, the second's on a variable that ends here. Safe: both are of memory `self` owns, and the result holds `self`'s
            // exclusive access for as long as it's there, as `mutableSpan` itself does.
            var elements = unsafe _overrideLifetime(mutableSpan, copying: ())
            let bytes = unsafe _overrideLifetime(MutableRawSpan(mutating: &elements), copying: ())
            return unsafe _overrideLifetime(bytes, mutating: &self)
        }
    }
}
