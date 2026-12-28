/// A field decoded from an HPACK field block or a QPACK field section: views of the block or section (literal strings sent as they are), of the decoder's memory
/// (Huffman-decoded strings, dynamic table entries), or of the static table; and whether it was sent as a never-indexed literal (RFC 7541 §6.2.3, RFC 9204 §4.5.4), which
/// an intermediary must forward the same way.
@frozen
public struct HTTPDecodedField: ~Escapable {
    /// The name's bytes (lowercase if the peer follows RFC 9113 §8.2.1 or RFC 9114 §4.2: ``HTTPFieldSectionValidator`` checks).
    public let name: RawSpan
    /// The value's bytes.
    public let value: RawSpan
    /// The name, if HTTPBytes knows it: from the static table's index, a dynamic table entry, or an exact lookup of a
    /// literal name (``HTTPFieldName/init(lowercase:)``). A known name is a valid lowercase name.
    public let knownName: HTTPFieldName?
    /// Whether it was a never-indexed literal.
    public let isNeverIndexed: Bool
    /// Whether the decoder found the name's and value's characters valid for HTTP/2 and HTTP/3 (RFC 9113 §8.2.1, RFC 9114 §4.2: a lowercase name
    /// without controls, spaces, or colons past the first byte; a value without NUL, CR, or LF, or whitespace at its ends).
    /// Checked once per literal and kept with dynamic table entries, so ``HTTPFieldSectionValidator`` needn't scan indexed
    /// fields again. `false` doesn't make a field malformed by itself: a pseudo-header field's name has a colon.
    public let hasValidCharacters: Bool

    @inlinable @inline(__always)
    @_lifetime(copy name, copy value)
    public init(name: RawSpan, value: RawSpan, knownName: HTTPFieldName?, isNeverIndexed: Bool, hasValidCharacters: Bool = false) {
        self.hasValidCharacters = hasValidCharacters
        self.name = name
        self.value = value
        self.knownName = knownName
        self.isNeverIndexed = isNeverIndexed
    }

    /// A decoded field's views, made from the decoder's addresses: depending on the block or section, and on the decoder, as its `next(in:)`'s
    /// result does.
    @inlinable @inline(__always)
    @_lifetime(copy block, &decoder)
    package init<Decoder: ~Copyable>(_ raw: DecodedField, block: RawSpan, decoder: inout Decoder) {
        let known = raw.knownName == 0xFF ? nil : HTTPFieldName(tableIndex: raw.knownName)
        // Unsafe: spans over decoded bytes (the block's, the decoder's scratch or table's, or the static tables' constant
        // data), `nameCount` and `valueCount` of them. Safe for as long as the result lives: it depends on the block and on
        // the decoder (this initializer's lifetime), which keep those bytes unchanged until the decoder is next used.
        name = unsafe _overrideLifetime(RawSpan(_unsafeStart: raw.name, byteCount: raw.nameCount), copying: block)
        value = unsafe _overrideLifetime(RawSpan(_unsafeStart: raw.value, byteCount: raw.valueCount), copying: block)
        knownName = known
        isNeverIndexed = raw.status == DecodedField.neverIndexedField
        hasValidCharacters = raw.characters == DynamicFieldTableEntry.nameIsValid | DynamicFieldTableEntry.valueIsValid
    }

    /// The field as a plain view (for ``HTTPFieldStore/append(_:flags:)``, with ``flags``).
    @inlinable
    public var view: HTTPFieldView {
        @_lifetime(copy self) get { HTTPFieldView(name: name, value: value, knownName: knownName) }
    }

    /// ``HTTPFieldStore/neverIndexed`` if it was a never-indexed literal, else 0.
    @inlinable
    public var flags: UInt8 { isNeverIndexed ? HTTPFieldStore.neverIndexed : 0 }
}

public extension HTTPFieldSectionValidator {
    /// Checks a decoded field: its characters only if the decoder didn't (``HTTPDecodedField/hasValidCharacters``: it checks a literal once, and dynamic table entries
    /// keep the verdict), then its place.
    @inlinable
    mutating func check(_ field: borrowing HTTPDecodedField) throws(HTTPFieldSectionError) {
        try check(name: field.name, value: field.value, knownName: field.knownName, charactersChecked: field.hasValidCharacters)
    }
}
