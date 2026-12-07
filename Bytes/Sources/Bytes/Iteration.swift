// `for`-`in` over `BytesReader`, through the standard library's `Iterable` (macOS 27 and aligned releases).
//
// `Iterable` iterators hand out a whole `Span` of elements per step, not one element per `next()` call, so a
// `for`-`in` loop compiles to an outer loop over spans and an inner loop over contiguous memory that the
// compiler vectorizes. Iterating never moves the cursor: it reads from the cursor's position onward.

// MARK: - BytesReader

extension GenericBytesReader: Iterable {
    /// A byte of the unread data.
    public typealias Element = UInt8
    /// The iterator: the standard library's, over the unread bytes as one span.
    public typealias BorrowingIterator = Span<UInt8>.BorrowingIterator

    /// Iterates the whole unread bytes, without consuming them, as one span of the underlying memory.
    ///
    /// ```swift
    /// var reader = BytesReader(data.span)
    /// for byte in reader { checksum &+= UInt32(byte) }
    /// ```
    ///
    /// Declare the reader with `var` (or take it `borrowing`): in Swift 6.4, a loop over a `let` reader
    /// heap-allocates the cursor once, because the compiler boxes a `~Copyable` `let` that an iterator
    /// borrows.
    ///
    /// - Returns: An iterator over the whole unread bytes (``remainingBytes``).
    @export(implementation)
    @_lifetime(borrow self)
    public func makeBorrowingIterator() -> Span<UInt8>.BorrowingIterator {
        Span<UInt8>.BorrowingIterator(Span(viewing: remainingBytes))
    }

    /// The number of unread bytes, exactly.
    @export(implementation)
    public var underestimatedCount: Int { remainingByteCount }
}

// MARK: - Typed views

public extension GenericBytesReader {
    /// The remaining whole `T` groups, as integers in `byteOrder`, for `for`-`in` loops.
    ///
    /// ```swift
    /// let lengths = reader.values(of: Byte3.self, .bigEndian) // UInt32s
    /// for length in lengths { total &+= length }
    /// ```
    ///
    /// Bind the view to a constant first: Swift 6.4 rejects `for`-`in` directly over a temporary
    /// `~Escapable` value ("lifetime-dependent variable escapes its scope"), including the standard
    /// library's own (`for x in array.span`).
    ///
    /// The cursor doesn't move. Trailing bytes too few for a whole `T` are skipped.
    ///
    /// - Parameters:
    ///   - type: The byte group to view the fields as, such as `Byte3.self`.
    ///   - byteOrder: The byte order of the fields.
    /// - Returns: A view of the values from the cursor's position, borrowing the same memory.
    @export(implementation)
    @_lifetime(copy self)
    func values<T: ByteGroup>(of type: T.Type, _ byteOrder: ByteOrder) -> ByteGroupValues<T> {
        ByteGroupValues(span: span, byteOffset: _byteOffset, bitOffset: _bitOffset, bitOrder: bitOrder, byteOrder: byteOrder)
    }
}

public extension BytesReader {
    /// The remaining whole `Bits<width>` values, in ``bitOrder``, for `for`-`in` loops.
    ///
    /// ```swift
    /// let nibbles = reader.values(of: Nibble.self)
    /// for nibble in nibbles { histogram[Int(nibble)] += 1 }
    /// ```
    ///
    /// As with ``values(of:_:)``, bind the view to a constant before looping over it. The cursor doesn't
    /// move. Trailing bits too few for a whole value are skipped.
    ///
    /// - Parameter type: The bit field to view the values as, such as `Nibble.self`.
    /// - Returns: A view of the values from the cursor's position, borrowing the same memory.
    @export(implementation)
    @_lifetime(copy self)
    func values<let width: Int>(of type: Bits<width>.Type) -> BitsValues<width> {
        BitsValues(span: span, byteOffset: _byteOffset, bitOffset: _bitOffset, bitOrder: bitOrder)
    }
}

/// The whole `T` groups from a position in a span, as integers in a byte order. See ``GenericBytesReader/values(of:_:)``.
public struct ByteGroupValues<T: ByteGroup>: Iterable, ~Escapable {
    /// A group's value, as an integer in the view's byte order.
    public typealias Element = T.Integer

    @export(implementation) let span: RawSpan
    @export(implementation) let byteOffset: Int
    @export(implementation) let bitOffset: Int
    @export(implementation) let bitOrder: BitOrder
    @export(implementation) let byteOrder: ByteOrder

    @export(implementation)
    @_lifetime(copy span)
    init(span: RawSpan, byteOffset: Int, bitOffset: Int, bitOrder: BitOrder, byteOrder: ByteOrder) {
        self.span = span
        self.byteOffset = byteOffset
        self.bitOffset = bitOffset
        self.bitOrder = bitOrder
        self.byteOrder = byteOrder
    }

    /// An iterator over the values, from the view's position.
    ///
    /// - Returns: The iterator.
    @export(implementation)
    @_lifetime(borrow self)
    public func makeBorrowingIterator() -> Iterator {
        Iterator(cursor: BytesReader(span, byteOffset: byteOffset, bitOffset: bitOffset, bitOrder: bitOrder), byteOrder: byteOrder)
    }

    /// The number of whole groups that remain, exactly.
    @export(implementation)
    public var underestimatedCount: Int {
        BytesReader(span, byteOffset: byteOffset, bitOffset: bitOffset, bitOrder: bitOrder).remainingByteCount / T.byteCount
    }

    /// Decodes up to 1,024 values at a time into its own buffer, and hands out a span of them.
    public struct Iterator: BorrowingIteratorProtocol, ~Copyable, ~Escapable {
        /// A group's value, as an integer in the view's byte order.
        public typealias Element = T.Integer

        @export(implementation) var cursor: BytesReader
        @export(implementation) let byteOrder: ByteOrder
        /// 1,024 values per span (2–16 KB): enough that per-span overhead is amortized, small enough to
        /// stay in L1 between being decoded and being read by the loop body.
        @export(implementation) var buffer = InlineArray<1024, T.Integer>(repeating: 0)
        @export(implementation) static var capacity: Int { 1024 }

        @export(implementation)
        @_lifetime(copy cursor)
        init(cursor: consuming BytesReader, byteOrder: ByteOrder) {
            self.cursor = cursor
            self.byteOrder = byteOrder
        }

        /// Decodes the next values into the iterator's buffer and returns them.
        ///
        /// - Parameter maxCount: The most values to return; at most 1,024 are, whatever it is.
        /// - Returns: The next values, valid until the next call; empty at the end.
        @export(implementation)
        @_lifetime(&self)
        @_lifetime(self: copy self)
        public mutating func nextSpan(maxCount: Int) -> Span<T.Integer> {
            var output = buffer.mutableSpan
            var count = 0
            let byteOrder = byteOrder
            // The limit is clamped at 0: a negative one moved the cursor before the span (`_forEach` trusts it).
            // Unsafe: unchecked stores. Safe: `_forEach` calls this at most `limit` times, which is at most
            // the buffer's capacity. Checked, the store is the only check left in `_forEach`'s loop, and it
            // stops the loop from vectorizing.
            cursor._forEach(T.self, limit: Swift.min(Swift.max(maxCount, 0), Self.capacity), staged: false) { group in
                unsafe output[unchecked: count] = group.integer(byteOrder)
                count &+= 1
            }
            return buffer.span.extracting(first: count)
        }
    }
}

/// The whole `Bits<width>` values from a position in a span. See ``GenericBytesReader/values(of:)``.
public struct BitsValues<let width: Int>: Iterable, ~Escapable {
    /// A `width`-bit value.
    public typealias Element = Bits<width>

    @export(implementation) let span: RawSpan
    @export(implementation) let byteOffset: Int
    @export(implementation) let bitOffset: Int
    @export(implementation) let bitOrder: BitOrder

    @export(implementation)
    @_lifetime(copy span)
    init(span: RawSpan, byteOffset: Int, bitOffset: Int, bitOrder: BitOrder) {
        self.span = span
        self.byteOffset = byteOffset
        self.bitOffset = bitOffset
        self.bitOrder = bitOrder
    }

    /// An iterator over the values, from the view's position.
    ///
    /// - Returns: The iterator.
    @export(implementation)
    @_lifetime(borrow self)
    public func makeBorrowingIterator() -> Iterator {
        Iterator(cursor: BytesReader(span, byteOffset: byteOffset, bitOffset: bitOffset, bitOrder: bitOrder))
    }

    /// The number of whole values that remain, exactly.
    @export(implementation)
    public var underestimatedCount: Int {
        BytesReader(span, byteOffset: byteOffset, bitOffset: bitOffset, bitOrder: bitOrder).remainingBitCount / width
    }

    /// Decodes up to 4,096 values at a time into its own buffer, and hands out a span of them.
    public struct Iterator: BorrowingIteratorProtocol, ~Copyable, ~Escapable {
        /// A `width`-bit value.
        public typealias Element = Bits<width>

        @export(implementation) var cursor: BytesReader
        /// 4,096 values per span (4 KB, from 512–4,096 bytes of input): a narrow width needs many values
        /// per span to amortize the per-span overhead.
        @export(implementation) var buffer = InlineArray<4096, Bits<width>>(repeating: .zero)
        @export(implementation) static var capacity: Int { 4096 }

        @export(implementation)
        @_lifetime(copy cursor)
        init(cursor: consuming BytesReader) {
            self.cursor = cursor
        }

        /// Decodes the next values into the iterator's buffer and returns them.
        ///
        /// - Parameter maxCount: The most values to return; at most 4,096 are, whatever it is.
        /// - Returns: The next values, valid until the next call; empty at the end.
        @export(implementation)
        @_lifetime(&self)
        @_lifetime(self: copy self)
        public mutating func nextSpan(maxCount: Int) -> Span<Bits<width>> {
            var output = buffer.mutableSpan
            var count = 0
            // 4,096 is a multiple of 8, so a view that starts byte-aligned ends each span on a byte boundary,
            // and the next span starts vectorized. Unchecked stores, for the reason above.
            cursor._forEach(Bits<width>.self, limit: Swift.min(Swift.max(maxCount, 0), Self.capacity)) { value in
                unsafe output[unchecked: count] = value
                count &+= 1
            }
            return buffer.span.extracting(first: count)
        }
    }
}
