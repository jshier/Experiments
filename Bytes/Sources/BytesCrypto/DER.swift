public import Bytes
internal import BytesBase64

// DER for keys and signatures, on the aligned reader with X.509's header parser, tags, and integer and bit-string
// checks (`ASN1DER.swift`, `X509Layout`): one strict reading of DER for everything. And PEM (RFC 7468), the Base64
// text around DER, for keys and certificates alike.

package extension GenericBytesReader where Mode == ByteAligned {
    /// Reads one DER element, which must have tag `tag`, and returns its contents: a primitive element's value.
    ///
    /// ```swift
    /// let identifier = try algorithm.readASN1Contents(.objectIdentifier)
    /// ```
    ///
    /// For a constructed element's children, ``readASN1(_:)`` returns a reader over the contents.
    ///
    /// - Parameter tag: The expected tag.
    /// - Returns: The element's contents, borrowing the reader's memory.
    /// - Throws: What ``readASN1Element(_:)`` throws.
    @_lifetime(copy self)
    mutating func readASN1Contents(_ tag: ASN1Tag) throws(BytesError) -> RawSpan {
        let element = try readASN1Element(tag)
        return span.extracting(element.contents)
    }
}

extension GenericBytesReader where Mode == ByteAligned {
    /// Reads an `INTEGER` that must be non-negative and returns its magnitude: its bytes without the leading zero DER
    /// puts before a high bit (empty for zero).
    ///
    /// - Throws: ``BytesError/invalidValue`` for a negative, empty, or non-minimal encoding, and what
    ///   ``readASN1Element(_:)`` throws.
    @_lifetime(copy self)
    mutating func readASN1UnsignedInteger() throws(BytesError) -> RawSpan {
        let contents = try readASN1Contents(.integer)
        try X509Layout.checkInteger(contents)
        let first = contents.byte(at: 0) // `checkInteger` requires a byte.
        guard first & 0x80 == 0 else { throw .invalidValue }
        return first == 0 ? contents.extracting(droppingFirst: 1) : contents
    }

    /// Reads a non-negative `INTEGER` that fits in 62 bits: a version number.
    ///
    /// - Throws: ``BytesError/invalidValue`` for a negative, non-minimal, or larger value, and what
    ///   ``readASN1Element(_:)`` throws.
    mutating func readASN1SmallInteger() throws(BytesError) -> Int {
        let value = try X509Layout.smallInteger(readASN1Contents(.integer))
        guard value >= 0 else { throw .invalidValue }
        return value
    }

    /// Reads a `BIT STRING` of whole bytes (no unused bits) and returns them.
    ///
    /// - Parameter tag: ``ASN1Tag/bitString``, or an implicit context-specific tag.
    /// - Throws: ``BytesError/invalidValue`` for unused bits, and what ``readASN1Element(_:)`` throws.
    @_lifetime(copy self)
    mutating func readASN1BitString(_ tag: ASN1Tag = .bitString) throws(BytesError) -> RawSpan {
        try X509Layout.readBitString(&self, tag, allowingUnusedBits: false)
    }
}

/// Parses `der`, which must be one element tagged `tag` and nothing after it, with `body` reading all its contents.
///
/// - Throws: What ``Bytes/GenericBytesReader/readASN1(_:_:)`` throws; ``BytesError/trailingData`` if bytes follow
///   the element.
func parseDER<R: ~Copyable>(
    _ der: RawSpan, _ tag: ASN1Tag, _ body: (inout AlignedBytesReader) throws(BytesError) -> R
) throws(BytesError) -> R {
    var reader = AlignedBytesReader(der)
    let result = try reader.readASN1(tag, body)
    try reader.expectEnd()
    return result
}

// MARK: - Writing

/// DER for what keys and signatures encode (a few hundred bytes), written into one array: an element's length comes
/// before its contents, so a constructed element whose size isn't computed first is written in place after a
/// reserved length and moved down once its size is known (`write(sectionPrefixedBy: .der)`); elements whose size is
/// known write it first. Secrets go only into elements whose lengths are computed first, so no copy of one is left
/// behind by a move.
enum DERWriter {
    /// The DER `body` writes, into an array of at most `maximumByteCount` bytes.
    ///
    /// - Parameters:
    ///   - maximumByteCount: A bound on what `body` writes, counting ``headerBound`` for each element whose length
    ///     isn't computed first (its reserved length).
    ///   - body: Writes the elements.
    /// - Precondition: `body` fits in `maximumByteCount` bytes.
    static func encode(maximumByteCount: Int, _ body: (inout AlignedBytesWriter) throws(BytesError) -> Void) -> [UInt8] {
        do throws(BytesError) {
            return try [UInt8](alignedByteCapacity: maximumByteCount, writing: body)
        } catch {
            preconditionFailure("DER longer than its bound: \(error)")
        }
    }

    /// The most an element's identifier and length take: 6 bytes.
    static var headerBound: Int { 1 &+ DERLength().maximumByteCount }

    /// The size of an element with `count` bytes of contents: identifier, length, contents.
    static func elementByteCount(contents count: Int) -> Int {
        // Lengths here are far below 4 GiB.
        1 &+ DERLength().byteCount(of: UInt64(count))! &+ count
    }
}

extension GenericBytesWriter where Mode == ByteAligned {
    /// Writes an element's identifier and length, for contents whose size is known.
    mutating func writeASN1Header(_ tag: ASN1Tag, length: Int) throws(BytesError) {
        try write(tag.rawValue)
        try write(UInt64(length), as: .der)
    }

    /// Writes an element with `contents`.
    mutating func writeASN1(_ tag: ASN1Tag, contents: RawSpan) throws(BytesError) {
        try write(tag.rawValue)
        try write(contents, prefixedBy: .der)
    }

    /// Writes a constructed element whose children `body` writes, in place after a reserved length (moved down
    /// once their size is known).
    mutating func writeASN1(_ tag: ASN1Tag, _ body: (inout Self) throws(BytesError) -> Void) throws(BytesError) {
        try write(tag.rawValue)
        try write(sectionPrefixedBy: .der, body)
    }

    /// Writes an object identifier.
    mutating func writeASN1(_ identifier: ASN1ObjectIdentifier) throws(BytesError) {
        try writeASN1(.objectIdentifier, contents: identifier.contents)
    }

    /// Writes a non-negative `INTEGER` from its big-endian magnitude (leading zeros dropped, one added before a high
    /// bit, as DER's shortest form requires).
    mutating func writeASN1UnsignedInteger(_ magnitude: RawSpan) throws(BytesError) {
        let significant = DERWriter.significantBytes(magnitude)
        let pad = significant.byteCount == 0 || significant.byte(at: 0) & 0x80 != 0
        try writeASN1Header(.integer, length: significant.byteCount &+ (pad ? 1 : 0))
        if pad { try write(0 as UInt8) }
        try write(significant)
    }

    /// Writes a `BIT STRING` of whole bytes.
    mutating func writeASN1BitString(_ contents: RawSpan, tag: ASN1Tag = .bitString) throws(BytesError) {
        try writeASN1Header(tag, length: contents.byteCount &+ 1)
        try write(0 as UInt8) // No unused bits.
        try write(contents)
    }
}

extension DERWriter {
    /// `magnitude` without its leading zero bytes.
    @_lifetime(copy magnitude)
    static func significantBytes(_ magnitude: RawSpan) -> RawSpan {
        var start = 0
        while start < magnitude.byteCount, magnitude.byte(at: start) == 0 {
            start &+= 1
        }
        return magnitude.extracting(droppingFirst: start)
    }

    /// The size of the `INTEGER` ``Bytes/GenericBytesWriter/writeASN1UnsignedInteger(_:)`` writes for `magnitude`.
    static func unsignedIntegerByteCount(_ magnitude: RawSpan) -> Int {
        let significant = significantBytes(magnitude)
        let pad = significant.byteCount == 0 || significant.byte(at: 0) & 0x80 != 0
        return elementByteCount(contents: significant.byteCount &+ (pad ? 1 : 0))
    }
}

/// PEM (RFC 7468): DER as Base64 between `-----BEGIN label-----` and `-----END label-----` lines.
///
/// ```swift
/// let certificates = try PEM.decodeAll(text, label: "CERTIFICATE")
/// let key = try PEM.decode(text, label: "PUBLIC KEY")
/// ```
///
/// Strict: every block, whatever its label, needs an end line with the same label, and its Base64 may hold only the
/// alphabet and whitespace, with the padding RFC 4648 requires and zero padding bits. Text between blocks is ignored.
///
/// A block may be a private key: what's decoded and not returned (a block before one that's no good, or that nobody asked for) is cleared. What's
/// returned is the caller's to clear (``secureZero(_:)-([UInt8])``), as is the text. A `String` can't be, nor the copy of one that isn't in UTF-8 already:
/// read a key from bytes, with ``PrivateKeyPEM``.
public enum PEM {
    /// Each block labeled `label` in `text`, decoded, in order. Blocks with other labels are skipped (`openssl ecparam
    /// -genkey` writes an "EC PARAMETERS" block before the key).
    ///
    /// - Parameters:
    ///   - text: PEM text's bytes (ASCII).
    ///   - label: The blocks' label: "CERTIFICATE", "PUBLIC KEY", "EC PRIVATE KEY", "PRIVATE KEY".
    /// - Returns: Each block's bytes (its DER), in order; empty if there are none.
    /// - Throws: ``BytesError/invalidValue`` for a block (of any label) whose end line is missing or mislabeled, or
    ///   whose Base64 is malformed.
    public static func decodeAll(_ text: RawSpan, label: String) throws(BytesError) -> [[UInt8]] {
        var documents: [[UInt8]] = []
        do {
            try decode(text, label: label, into: &documents)
        } catch {
            clear(&documents)
            throw error
        }
        return documents
    }

    /// Writes over each block of `documents`.
    static func clear(_ documents: inout [[UInt8]]) {
        for index in documents.indices {
            secureZero(&documents[index])
        }
    }

    /// Adds each block labeled `label` in `text` to `documents`, decoded, in order: those before a block that's no good stay.
    static func decode(_ text: RawSpan, label: String, into documents: inout [[UInt8]]) throws(BytesError) {
        let wanted = Array(label.utf8)
        var offset = 0
        while let block = try block(in: text, from: &offset) {
            if text.extracting(block.label).bytesEqual(wanted.span.bytes) {
                try documents.append(decodeBase64(text.extracting(block.body)))
            }
        }
    }

    /// The next block at or after `offset`, which moves past it: where its label is and what's between its lines; nil after the last.
    static func block(in text: RawSpan, from offset: inout Int) throws(BytesError) -> (label: Range<Int>, body: Range<Int>)? {
        guard let begin = text.firstByteOffset(of: beginPrefix, from: offset) else { return nil }
        // The label runs to the next "-----".
        let labelStart = begin &+ Byte11.byteCount
        guard let labelEnd = text.firstByteOffset(of: dashes, from: labelStart) else { throw .invalidValue }
        let bodyStart = labelEnd &+ Byte5.byteCount
        guard let end = text.firstByteOffset(of: endPrefix, from: bodyStart) else { throw .invalidValue }
        let endLabelStart = end &+ Byte9.byteCount
        guard let endLabelEnd = text.firstByteOffset(of: dashes, from: endLabelStart),
              text.extracting(labelStart..<labelEnd).bytesEqual(text.extracting(endLabelStart..<endLabelEnd)) else { throw .invalidValue }
        offset = endLabelEnd &+ Byte5.byteCount
        return (labelStart..<labelEnd, bodyStart..<end)
    }

    /// Each block labeled `label` in `text`, decoded, as ``decodeAll(_:label:)-(RawSpan,_)``.
    ///
    /// - Parameters:
    ///   - text: PEM text.
    ///   - label: The blocks' label.
    /// - Returns: Each block's bytes, in order.
    /// - Throws: As ``decodeAll(_:label:)-(RawSpan,_)``.
    public static func decodeAll(_ text: String, label: String) throws(BytesError) -> [[UInt8]] {
        var contiguous = text
        contiguous.makeContiguousUTF8()
        let utf8 = contiguous.utf8
        return try decodeAll(utf8.span.bytes, label: label)
    }

    /// The first block labeled `label` in `text`, decoded.
    ///
    /// - Parameters:
    ///   - text: PEM text.
    ///   - label: The block's label.
    /// - Returns: The block's bytes (its DER).
    /// - Throws: ``BytesError/insufficientData`` if there's no block with that label, and what
    ///   ``decodeAll(_:label:)-(RawSpan,_)`` throws.
    public static func decode(_ text: String, label: String) throws(BytesError) -> [UInt8] {
        var documents = try decodeAll(text, label: label)
        guard !documents.isEmpty else { throw .insufficientData }
        // (Taken out, not copied: the rest are cleared.)
        var first: [UInt8] = []
        swap(&first, &documents[0])
        clear(&documents)
        return first
    }

    /// Calls `body` with the first block in `text` labeled `label`, or, if there's none, the first labeled `other`, and which of them it was; then clears it.
    ///
    /// - Throws: ``BytesError/insufficientData`` if there's neither, what ``decodeAll(_:label:)-(RawSpan,_)`` throws, and what `body` does.
    static func withSecret<R>(
        _ text: String, label: String, or other: String, _ body: (RawSpan, _ isOther: Bool) throws(BytesError) -> R
    ) throws(BytesError) -> R {
        var documents = try decodeAll(text, label: label)
        let isOther = documents.isEmpty
        if isOther { documents = try decodeAll(text, label: other) }
        defer { clear(&documents) }
        guard let der = documents.first else { throw .insufficientData }
        return try body(der.span.bytes, isOther)
    }

    /// `der` as a PEM block: Base64 in lines of 64 characters between the boundary lines, each line ending in a
    /// newline (RFC 7468's strict form, as OpenSSL writes it).
    ///
    /// - Parameters:
    ///   - der: The bytes.
    ///   - label: The block's label, such as "PUBLIC KEY".
    /// - Returns: The PEM text.
    public static func encode(_ der: RawSpan, label: String) -> String {
        // Interpolated, so native and contiguous: `utf8Span` needs that.
        let begin = "-----BEGIN \(label)-----\n", end = "-----END \(label)-----\n"
        // 48 bytes are a line's 64 characters.
        let lineCount = (der.byteCount &+ 47) / 48
        let capacity = begin.utf8.count &+ Base64.encodedByteCount(of: der.byteCount) &+ lineCount &+ end.utf8.count
        return String(utf8Capacity: capacity) { writer in
            // Can't throw: the capacity is the text's exact length.
            try! writer.write(begin.utf8Span.span.bytes)
            var start = 0
            while start < der.byteCount {
                let lineEnd = min(der.byteCount, start &+ 48)
                try! Base64.encode(der.extracting(start..<lineEnd), into: &writer)
                try! writer.write("\n")
                start = lineEnd
            }
            try! writer.write(end.utf8Span.span.bytes)
        }
    }

    // The boundary lines' fixed parts, as byte groups (constants once inlined), found with Bytes' SIMD search.
    static var beginPrefix: Byte11 { "-----BEGIN " }
    static var endPrefix: Byte9 { "-----END " }
    static var dashes: Byte5 { "-----" }

    /// Strict Base64 (RFC 4648, 4, the standard alphabet) with whitespace ignored: padding only at the end and only
    /// as much as the last group needs, and the padding bits zero. BytesBase64's decoder; every way the text can be
    /// wrong is ``BytesError/invalidValue`` here, as PEM's errors say. What was decoded before the error is cleared: it may be a key's.
    package static func decodeBase64(_ text: RawSpan) throws(BytesError) -> [UInt8] {
        var isValid = true
        var bytes = [UInt8](alignedByteCapacity: Base64.maximumDecodedByteCount(of: text.byteCount)) { writer in
            do {
                try Base64.decode(ignoringWhitespaceIn: text, into: &writer)
            } catch {
                isValid = false
                // The writer's back at its start, before what was decoded: that goes. (Can't throw: it's the room there is.)
                try! writer.write(repeating: 0, count: writer.remainingByteCount)
            }
        }
        guard isValid else {
            secureZero(&bytes)
            throw .invalidValue
        }
        return bytes
    }
}
