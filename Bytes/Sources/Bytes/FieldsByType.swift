// Fields read and written by their declared type, whatever it is: what `@BinaryRecord` generates for a field whose
// type it can't see through (a type alias, an enum, an option set). Integers follow the rule spelled types do in a
// record: fixed-width signed types are two's complement fields, `Int` and unsigned types the field's unsigned
// value. Anything else goes through its raw value.

public extension GenericBytesReader {
    /// Reads a `T` field in `byteOrder` as an `I`, by `I`'s signedness: two's complement for a fixed-width
    /// signed type (`Int8` through `Int64`, or an alias of one), the unsigned value for `Int` and unsigned types.
    ///
    /// ```swift
    /// typealias Delta = Int32
    /// let delta = try reader.read(Delta.self, asField: Byte3.self, .littleEndian)   // FF FF FF → -1
    /// ```
    ///
    /// Signed fields are sign-extended through 64 bits.
    ///
    /// - Parameters:
    ///   - type: The integer type to read.
    ///   - fieldType: The byte group the field is stored as.
    ///   - byteOrder: The byte order of the field.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain than the field takes;
    ///   ``BytesError/invalidValue`` if `I` can't represent the value. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<I: FixedWidthInteger, T: ByteGroup>(
        _ type: I.Type, asField fieldType: T.Type, _ byteOrder: ByteOrder
    ) throws(BytesError) -> I {
        let raw = try peek(T.self, byteOrder)
        guard let value = Self._fieldValue(I.self, raw, byteCount: T.byteCount) else { throw .invalidValue }
        _byteOffset &+= T.byteCount
        return value
    }

    /// Reads a `T` field in `byteOrder` as an `R`, through its raw value, read as
    /// ``read(_:asField:_:)-(I.Type,_,_)`` reads an integer.
    ///
    /// - Parameters:
    ///   - type: The type to read, such as an enum or an option set.
    ///   - fieldType: The byte group the field is stored as.
    ///   - byteOrder: The byte order of the field.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if fewer bytes remain than the field takes;
    ///   ``BytesError/invalidValue`` if the field isn't a valid raw value. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<R: RawRepresentable, T: ByteGroup>(
        _ type: R.Type, asField fieldType: T.Type, _ byteOrder: ByteOrder
    ) throws(BytesError) -> R where R.RawValue: FixedWidthInteger {
        let raw = try peek(T.self, byteOrder)
        guard let rawValue = Self._fieldValue(R.RawValue.self, raw, byteCount: T.byteCount),
              let value = R(rawValue: rawValue) else { throw .invalidValue }
        _byteOffset &+= T.byteCount
        return value
    }

    /// Reads a byte as an `I`, by `I`'s signedness, as ``read(_:asField:_:)-(I.Type,_,_)``.
    ///
    /// - Parameters:
    ///   - type: The integer type to read.
    ///   - fieldType: `Byte.self`.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains; ``BytesError/invalidValue`` if `I`
    ///   can't represent the value. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<I: FixedWidthInteger>(_ type: I.Type, asField fieldType: Byte.Type) throws(BytesError) -> I {
        let byte = try peek(Byte.self).rawValue
        guard let value = Self._fieldValue(I.self, byte, byteCount: 1) else { throw .invalidValue }
        _advance(bitCount: 8)
        return value
    }

    /// Reads a byte as an `R`, through its raw value.
    ///
    /// - Parameters:
    ///   - type: The type to read.
    ///   - fieldType: `Byte.self`.
    /// - Returns: The value.
    /// - Throws: ``BytesError/insufficientData`` if no whole byte remains; ``BytesError/invalidValue`` if the
    ///   byte isn't a valid raw value. Nothing is consumed either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<R: RawRepresentable>(_ type: R.Type, asField fieldType: Byte.Type) throws(BytesError) -> R
        where R.RawValue: FixedWidthInteger {
        let byte = try peek(Byte.self).rawValue
        guard let rawValue = Self._fieldValue(R.RawValue.self, byte, byteCount: 1),
              let value = R(rawValue: rawValue) else { throw .invalidValue }
        _advance(bitCount: 8)
        return value
    }

    /// `raw`, a `byteCount`-byte field's unsigned value, as an `I`: sign-extended for a fixed-width signed `I`,
    /// as is for `Int` and unsigned types; `nil` if it doesn't fit.
    @export(implementation) @inline(__always)
    internal static func _fieldValue<I: FixedWidthInteger, U: FixedWidthInteger & UnsignedInteger>(
        _: I.Type, _ raw: U, byteCount: Int
    ) -> I? {
        guard I.isSigned && I.self != Int.self else { return I(exactly: raw) }
        let bits = 8 &* byteCount
        if bits <= 64 {
            let shift = UInt64(64 &- bits)
            return I(exactly: Int64(bitPattern: UInt64(truncatingIfNeeded: raw) &<< shift) &>> Int64(shift))
        }
        // Wider than 64 bits (rare): sign-extended to U's width, then converted by magnitude, as -m is ~(m - 1)
        // (which reaches I.min without overflowing).
        let fieldMask = U.max &>> (U.bitWidth &- bits)
        guard raw &>> (bits &- 1) & 1 != 0 else { return I(exactly: raw & fieldMask) }
        let magnitudeLessOne = ~(raw | ~fieldMask) // -(value) - 1, as an unsigned number.
        guard let complement = I(exactly: magnitudeLessOne) else { return nil }
        return ~complement
    }
}

public extension GenericBytesReader where Mode: ByteOrderedCursorMode {
    /// Reads a `T` field in the cursor's byte order as an `I`, by `I`'s signedness, as
    /// ``GenericBytesReader/read(_:asField:_:)-(I.Type,_,_)``.
    ///
    /// - Parameters:
    ///   - type: The integer type to read.
    ///   - fieldType: The byte group the field is stored as.
    /// - Returns: The value.
    /// - Throws: As ``GenericBytesReader/read(_:asField:_:)-(I.Type,_,_)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<I: FixedWidthInteger, T: ByteGroup>(_ type: I.Type, asField fieldType: T.Type) throws(BytesError) -> I {
        try read(I.self, asField: T.self, Mode.byteOrder)
    }

    /// Reads a `T` field in the cursor's byte order as an `R`, through its raw value.
    ///
    /// - Parameters:
    ///   - type: The type to read.
    ///   - fieldType: The byte group the field is stored as.
    /// - Returns: The value.
    /// - Throws: As ``GenericBytesReader/read(_:asField:_:)-(R.Type,_,_)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func read<R: RawRepresentable, T: ByteGroup>(_ type: R.Type, asField fieldType: T.Type) throws(BytesError) -> R
        where R.RawValue: FixedWidthInteger {
        try read(R.self, asField: T.self, Mode.byteOrder)
    }
}

public extension GenericBytesWriter {
    /// Writes `value` as a `T` field in `byteOrder`, by its type's signedness: the write side of
    /// ``GenericBytesReader/read(_:asField:_:)-(I.Type,_,_)``.
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - fieldType: The byte group to store the field as.
    ///   - byteOrder: The byte order of the field.
    /// - Throws: ``BytesError/invalidValue`` if the field can't hold `value`; ``BytesError/insufficientCapacity``
    ///   if there isn't room. Nothing is written either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<I: FixedWidthInteger, T: ByteGroup>(
        _ value: I, asField fieldType: T.Type, _ byteOrder: ByteOrder
    ) throws(BytesError) {
        guard let field = Self._field(value, byteCount: T.byteCount, as: T.Integer.self) else { throw .invalidValue }
        try write(T(field, byteOrder))
    }

    /// Writes `value`'s raw value as a `T` field in `byteOrder`, as
    /// ``write(_:asField:_:)-(I,_,_)`` writes an integer.
    ///
    /// - Parameters:
    ///   - value: The value whose raw value to write.
    ///   - fieldType: The byte group to store the field as.
    ///   - byteOrder: The byte order of the field.
    /// - Throws: As ``write(_:asField:_:)-(I,_,_)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<R: RawRepresentable, T: ByteGroup>(
        _ value: R, asField fieldType: T.Type, _ byteOrder: ByteOrder
    ) throws(BytesError) where R.RawValue: FixedWidthInteger {
        try write(value.rawValue, asField: T.self, byteOrder)
    }

    /// Writes `value` as a byte, by its type's signedness.
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - fieldType: `Byte.self`.
    /// - Throws: ``BytesError/invalidValue`` if a byte can't hold `value`; ``BytesError/insufficientCapacity`` if
    ///   there isn't room. Nothing is written either way.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<I: FixedWidthInteger>(_ value: I, asField fieldType: Byte.Type) throws(BytesError) {
        guard let field = Self._field(value, byteCount: 1, as: UInt8.self) else { throw .invalidValue }
        try write(Byte(_unchecked: field))
    }

    /// Writes `value`'s raw value as a byte, by its type's signedness.
    ///
    /// - Parameters:
    ///   - value: The value whose raw value to write.
    ///   - fieldType: `Byte.self`.
    /// - Throws: As ``write(_:asField:)-(I,Byte.Type)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<R: RawRepresentable>(_ value: R, asField fieldType: Byte.Type) throws(BytesError)
        where R.RawValue: FixedWidthInteger {
        try write(value.rawValue, asField: Byte.self)
    }

    /// `value` as a `byteCount`-byte field's bits in a `U`: two's complement for a fixed-width signed type, the
    /// unsigned value for `Int` and unsigned types; `nil` if the field can't hold it.
    @export(implementation) @inline(__always)
    internal static func _field<I: FixedWidthInteger, U: FixedWidthInteger & UnsignedInteger>(
        _ value: I, byteCount: Int, as _: U.Type
    ) -> U? {
        let bits = 8 &* byteCount
        if I.isSigned && I.self != Int.self {
            // In range when the bits above the field's top bit repeat it.
            guard bits >= I.bitWidth || (value &<< (I.bitWidth &- bits)) &>> (I.bitWidth &- bits) == value else { return nil }
            return U(truncatingIfNeeded: value) & (U.max &>> (U.bitWidth &- bits))
        }
        guard value >= 0, let field = U(exactly: value), field <= U.max &>> (U.bitWidth &- bits) else { return nil }
        return field
    }
}

public extension GenericBytesWriter where Mode: ByteOrderedCursorMode {
    /// Writes `value` as a `T` field in the writer's byte order, by its type's signedness.
    ///
    /// - Parameters:
    ///   - value: The value.
    ///   - fieldType: The byte group to store the field as.
    /// - Throws: As ``GenericBytesWriter/write(_:asField:_:)-(I,_,_)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<I: FixedWidthInteger, T: ByteGroup>(_ value: I, asField fieldType: T.Type) throws(BytesError) {
        try write(value, asField: T.self, Mode.byteOrder)
    }

    /// Writes `value`'s raw value as a `T` field in the writer's byte order.
    ///
    /// - Parameters:
    ///   - value: The value whose raw value to write.
    ///   - fieldType: The byte group to store the field as.
    /// - Throws: As ``GenericBytesWriter/write(_:asField:_:)-(I,_,_)``.
    @export(implementation) @inline(__always)
    @_lifetime(self: copy self)
    mutating func write<R: RawRepresentable, T: ByteGroup>(_ value: R, asField fieldType: T.Type) throws(BytesError)
        where R.RawValue: FixedWidthInteger {
        try write(value.rawValue, asField: T.self, Mode.byteOrder)
    }
}
