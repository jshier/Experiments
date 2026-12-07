// IEEE 754 values in a stated byte order: `Float` and `Double` from (and to) their bit patterns. In native order,
// `load(Float.self)` reads one without a swap.

public extension GenericBytesReader {
    /// Reads a `Float` from its 4 bytes in `byteOrder` (IEEE 754 binary32).
    ///
    /// - Parameters:
    ///   - type: `Float.self`.
    ///   - byteOrder: The byte order of the value's bit pattern.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than 4 whole bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read(_ type: Float.Type, _ byteOrder: ByteOrder) throws(BytesError) -> Float {
        try Float(bitPattern: read(Byte4.self, byteOrder))
    }

    /// Reads a `Double` from its 8 bytes in `byteOrder` (IEEE 754 binary64).
    ///
    /// - Parameters:
    ///   - type: `Double.self`.
    ///   - byteOrder: The byte order of the value's bit pattern.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than 8 whole bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read(_ type: Double.Type, _ byteOrder: ByteOrder) throws(BytesError) -> Double {
        try Double(bitPattern: read(Byte8.self, byteOrder))
    }
}

public extension GenericBytesReader where Mode: ByteOrderedCursorMode {
    /// Reads a `Float` from its 4 bytes in the cursor's byte order.
    ///
    /// - Parameter type: `Float.self`.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than 4 bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read(_ type: Float.Type) throws(BytesError) -> Float {
        try read(Float.self, Mode.byteOrder)
    }

    /// Reads a `Double` from its 8 bytes in the cursor's byte order.
    ///
    /// - Parameter type: `Double.self`.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer than 8 bytes remain, consuming nothing.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read(_ type: Double.Type) throws(BytesError) -> Double {
        try read(Double.self, Mode.byteOrder)
    }
}

public extension GenericBytesWriter {
    /// Writes `value`'s 4-byte bit pattern in `byteOrder` (IEEE 754 binary32).
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - byteOrder: The byte order of the bit pattern.
    /// - Throws: ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ value: Float, _ byteOrder: ByteOrder) throws(BytesError) {
        try write(value.bitPattern, as: Byte4.self, byteOrder)
    }

    /// Writes `value`'s 8-byte bit pattern in `byteOrder` (IEEE 754 binary64).
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - byteOrder: The byte order of the bit pattern.
    /// - Throws: ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ value: Double, _ byteOrder: ByteOrder) throws(BytesError) {
        try write(value.bitPattern, as: Byte8.self, byteOrder)
    }
}

public extension GenericBytesWriter where Mode: ByteOrderedCursorMode {
    /// Writes `value`'s 4-byte bit pattern in the writer's byte order.
    ///
    /// - Parameter value: The value.
    /// - Throws: ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ value: Float) throws(BytesError) {
        try write(value, Mode.byteOrder)
    }

    /// Writes `value`'s 8-byte bit pattern in the writer's byte order.
    ///
    /// - Parameter value: The value.
    /// - Throws: ``BytesError/insufficientCapacity`` if there isn't room. Nothing is written.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write(_ value: Double) throws(BytesError) {
        try write(value, Mode.byteOrder)
    }
}
