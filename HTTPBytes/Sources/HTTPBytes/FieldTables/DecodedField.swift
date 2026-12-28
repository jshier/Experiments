/// What the out-of-line step of HPACK's or QPACK's decoder found: a field's addresses (placeholders for none), the block's or section's end, or an error.
@frozen @usableFromInline @safe
package struct DecodedField {
    @usableFromInline package var name: UnsafeRawPointer
    @usableFromInline package var nameCount: Int
    @usableFromInline package var value: UnsafeRawPointer
    @usableFromInline package var valueCount: Int
    /// ``HTTPFieldName/index``, or 0xFF.
    @usableFromInline package var knownName: UInt8
    /// `DynamicFieldTableEntry.nameIsValid | valueIsValid` when the characters are known to be valid (RFC 9113 §8.2.1).
    @usableFromInline package var characters: UInt8
    /// `field`, `neverIndexedField`, `end`, or an error's code (`HPACKError(code:)`, `QPACKError(code:)`: 16 and up).
    @usableFromInline package var status: UInt8

    @inlinable package static var field: UInt8 { 0 }
    @inlinable package static var neverIndexedField: UInt8 { 1 }
    @inlinable package static var end: UInt8 { 2 }
    /// Internal to HPACK's decoder: a literal too large to decode, skipped in a block already past its limit; the decoder
    /// goes on to the next representation (never returned).
    @inlinable package static var skipped: UInt8 { 3 }

    @inlinable @inline(__always)
    package init(name: UnsafeRawPointer, nameCount: Int, value: UnsafeRawPointer, valueCount: Int, knownName: UInt8, characters: UInt8,
                 status: UInt8) {
        self.characters = characters
        unsafe self.name = name
        self.nameCount = nameCount
        unsafe self.value = value
        self.valueCount = valueCount
        self.knownName = knownName
        self.status = status
    }

    /// Whether it's a field whose name and value have valid characters.
    @inlinable package var isValidField: Bool {
        status < Self.end && characters == DynamicFieldTableEntry.nameIsValid | DynamicFieldTableEntry.valueIsValid
    }

    @inlinable @inline(__always)
    package init(status: UInt8) {
        // Unsafe: placeholder addresses, never read (a status has no field).
        let none = unsafe UnsafeRawPointer(bitPattern: 1).unsafelyUnwrapped
        unsafe self.init(name: none, nameCount: 0, value: none, valueCount: 0, knownName: 0xFF, characters: 0, status: status)
    }
}
