// What HPACK's and QPACK's decoders share below their representations: prefix integers, string literals (raw or
// Huffman-coded), and the verdicts on names' and values' characters. Each decoder has its own representations, table
// references, limits, and errors.

import Bytes

/// Why a string couldn't be read, for each decoder to say in its own error's words (in the order they're checked).
@usableFromInline
package enum FieldStringStatus {
    @inlinable package static var ok: UInt8 { 0 }
    /// The bytes end before the string does.
    @inlinable package static var truncated: UInt8 { 1 }
    @inlinable package static var integerOverflow: UInt8 { 2 }
    @inlinable package static var invalidHuffmanCode: UInt8 { 3 }
    /// Past the scratch's limit (or a decoder's own).
    @inlinable package static var tooLarge: UInt8 { 4 }
}

/// How a string literal was sent.
@usableFromInline
package enum FieldStringCoding {
    @inlinable package static var raw: UInt8 { 0 }
    @inlinable package static var huffman: UInt8 { 1 }
    /// The decoded bytes have NUL, LF, or CR: the Huffman decoder says.
    @inlinable package static var huffmanWithForbidden: UInt8 { 2 }
}

/// A string literal as a decoder's step found it: its address (in the bytes read, or the scratch buffer) and length, a
/// ``FieldStringStatus``, and a ``FieldStringCoding``.
@frozen @usableFromInline @safe
package struct DecodedFieldString {
    @usableFromInline package var address: UnsafeRawPointer?
    @usableFromInline package var count: Int
    @usableFromInline package var status: UInt8
    @usableFromInline package var coding: UInt8 = 0

    @inlinable @inline(__always)
    package init(_ address: UnsafeRawPointer?, _ count: Int, _ status: UInt8) {
        unsafe self.address = address
        self.count = count
        self.status = status
    }

    /// A string that couldn't be read.
    @inlinable @inline(__always)
    package init(failed status: UInt8) { unsafe self.init(nil, 0, status) }

    /// Whether the string's bytes are a valid field value (RFC 9113 §8.2.1, RFC 9114 §4.2): for a Huffman-coded one, the
    /// decoder said whether it had NUL, LF, or CR, so only its ends are checked; a raw one is scanned.
    @inlinable @inline(__always)
    package var isValidValue: Bool {
        // Unsafe: a string read without a failure (the caller's condition) has an address, `count` bytes of it.
        let value = unsafe address.unsafelyUnwrapped
        if coding == FieldStringCoding.raw {
            return unsafe HTTPFieldSectionValidator.isValidValue(RawSpan(_unsafeStart: value, byteCount: count))
        }
        guard coding == FieldStringCoding.huffman else { return false }
        guard count > 0 else { return true }
        // Unsafe: the value's first and last bytes. Safe: count > 0.
        let first = unsafe value.load(as: UInt8.self), last = unsafe value.load(fromByteOffset: count &- 1, as: UInt8.self)
        return first != 0x20 && first != 0x09 && last != 0x20 && last != 0x09
    }
}

/// The known name (its table index, or 0xFF) that a literal name spells, and whether its characters are a name's
/// (``DynamicFieldTableEntry/nameIsValid``): checked once, as a dynamic entry keeps the verdict.
@inlinable @inline(__always)
package func lookUpLiteralName(_ address: UnsafeRawPointer, _ count: Int) -> (known: UInt8, characters: UInt8) {
    // Unsafe: a span over the name just decoded, `count` bytes, used only for the lookup and check.
    let name = unsafe RawSpan(_unsafeStart: address, byteCount: count)
    if let found = HTTPFieldName(lowercase: name) { return (found.index, DynamicFieldTableEntry.nameIsValid) }
    return (0xFF, HTTPFieldSectionValidator.isValidRegularName(name) ? DynamicFieldTableEntry.nameIsValid : 0)
}

/// The integer at `position` whose first byte is `first` and whose prefix is `mask`, moved past: its value,
/// `prefixIntegerTruncated`, or `prefixIntegerOverflow`.
///
/// - Parameter isWide: Whether integers go to 62 bits, as QPACK's do, rather than HPACK's 32: a constant.
@inlinable @inline(__always)
package func readPrefixInteger(_ base: UnsafePointer<UInt8>, _ count: Int, _ position: inout Int, _ first: Int, mask: Int, isWide: Bool) -> Int {
    let value = first & mask
    guard value == mask else {
        position &+= 1
        return value
    }
    // One byte more, as a rule: a name's index in the static table past a prefix of three or four bits, or a longer string.
    // Unsafe: an unchecked read. Safe: `position + 1` is below `count`.
    if position &+ 1 < count, case let next = Int(unsafe base[position &+ 1]), next < 0x80 {
        position &+= 2
        return mask &+ next
    }
    // Unsafe: reads within `count`, as the caller's `first` was.
    return isWide ? unsafe readPrefixInteger62Continuation(base, count, &position, mask)
        : unsafe readPrefixIntegerContinuation(base, count, &position, mask)
}

/// The room a string literal decodes into, a decoder's own: `limit` bytes, and 16 more that are allocated past them.
@frozen @usableFromInline @safe
package struct FieldStringScratch {
    @usableFromInline let base: UnsafeMutableRawPointer
    @usableFromInline let limit: Int

    @inlinable @inline(__always)
    package init(_ base: UnsafeMutableRawPointer, limit: Int) {
        unsafe self.base = base
        self.limit = limit
    }

    /// The `length` bytes of a string at `position`, moved past: raw, their address; Huffman-coded, decoded at `offset` (0, or
    /// the length of a name decoded before: at most the limit). Never more than the limit's bytes once decoded, or `tooLarge`.
    ///
    /// The caller checked that they're all there.
    @inlinable @inline(__always)
    package func string(_ base: UnsafePointer<UInt8>, _ position: inout Int, length: Int, isHuffman: Bool, at offset: Int, skips: Bool = false,
                        limitsRaw: Bool = false) -> DecodedFieldString {
        // Unsafe: the string's address in the bytes. Safe: `length` bytes from `position` are within them (the caller checked).
        let start = unsafe UnsafeRawPointer(base + position)
        position &+= length
        if !isHuffman, limitsRaw, length > limit { return DecodedFieldString(failed: FieldStringStatus.tooLarge) }
        if !isHuffman { return unsafe DecodedFieldString(start, length, FieldStringStatus.ok) }
        if skips { return DecodedFieldString(failed: FieldStringStatus.tooLarge) }
        assert(offset >= 0 && offset <= limit, "a value decodes after a name in the scratch buffer")
        // Unsafe: decodes into the scratch buffer from `offset`, with its room (the limit and 16 bytes more, allocated) as the
        // capacity. Safe: `offset` is at most the limit, so the room is at least 16 bytes and the start is inside.
        let output = unsafe (self.base + offset).assumingMemoryBound(to: UInt8.self)
        let result = unsafe huffmanDecode(input: start, inputCount: length, output: output, capacity: limit &+ 16 &- offset)
        if result == huffmanInvalid { return DecodedFieldString(failed: FieldStringStatus.invalidHuffmanCode) }
        let decoded = result & (huffmanForbiddenCharacters &- 1)
        if result < 0 || decoded > limit &- offset { return DecodedFieldString(failed: FieldStringStatus.tooLarge) }
        var string = unsafe DecodedFieldString(UnsafeRawPointer(output), decoded, FieldStringStatus.ok)
        string.coding = result >= huffmanForbiddenCharacters ? FieldStringCoding.huffmanWithForbidden : FieldStringCoding.huffman
        return string
    }

    /// The string literal at `position` whose length has the prefix `mask`, with H in the bit above it (RFC 7541 §5.2, RFC
    /// 9204 §4.1.2), moved past.
    ///
    /// - Parameters:
    ///   - skips: Not to decode it: `tooLarge` if it's Huffman-coded.
    ///   - limitsRaw: Whether a raw string, too, is held to the limit: a constant.
    @inlinable @inline(__always)
    package func literal(_ base: UnsafePointer<UInt8>, _ count: Int, _ position: inout Int, mask: Int, isWide: Bool, at offset: Int,
                         skips: Bool = false, limitsRaw: Bool = false) -> DecodedFieldString {
        guard position < count else { return DecodedFieldString(failed: FieldStringStatus.truncated) }
        // Unsafe: an unchecked read. Safe: position < count.
        let first = Int(unsafe base[position])
        let length = unsafe readPrefixInteger(base, count, &position, first, mask: mask, isWide: isWide)
        if length < 0 {
            return DecodedFieldString(failed: length == prefixIntegerTruncated ? FieldStringStatus.truncated : FieldStringStatus.integerOverflow)
        }
        guard length <= count &- position else { return DecodedFieldString(failed: FieldStringStatus.truncated) }
        return unsafe string(base, &position, length: length, isHuffman: first & (mask &+ 1) != 0, at: offset, skips: skips, limitsRaw: limitsRaw)
    }
}
