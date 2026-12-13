import Bytes
import BytesBase64
import BytesCompression
import BytesMacros

// XAR (the eXtensible ARchiver format), what `.xip` and `.pkg` files are: a big-endian header, a table of contents
// (XML, zlib-compressed), then the heap, which holds the TOC's checksum, its signature, and each member file's data.
//
//     "xar!" | header size u16 | version u16 (1) | TOC compressed size u64 | TOC size u64 | checksum algorithm u32
//     [header padding] | TOC (zlib) | heap
//
// Heap offsets in the TOC are from the heap's start: the header's size plus the compressed TOC's.

/// A XAR header's fixed fields (28 bytes; a header may be longer, holding a checksum algorithm's name).
@BinaryRecord(.bigEndian)
struct XARHeaderRecord {
    @Magic(ascii: "xar!") var magic: Magic
    @Field(Byte2.self) var headerSize: Int
    @Field(Byte2.self) var version: Int
    @Field(Byte8.self) var tocCompressedSize: Int
    @Field(Byte8.self) var tocSize: Int
    @Field(Byte4.self) var checksumAlgorithm: UInt32
}

/// A XAR archive's table of contents: what the readers here need of it.
public struct XARTableOfContents: Sendable {
    /// The TOC checksum's place in the heap and algorithm (`sha1`, `sha256`, …).
    public var checksum: (offset: Int, size: Int, style: String)?
    /// The signature's place in the heap, its style (`RSA`), and its certificate chain (DER, leaf first).
    public var signature: (offset: Int, size: Int, style: String, certificates: [[UInt8]])?
    /// The member files (at the TOC's top level).
    public var files: [XARFile] = []
    /// When the archive was made (`creation-time`, UTC), in seconds since 1970: the time its certificates must be valid at.
    public var creationTime: Int64?
}

/// A member file of a XAR archive.
public struct XARFile: Sendable {
    public var name = ""
    public var type = ""
    /// Its data in the heap: offset and stored length, its size once decoded, and how it's encoded
    /// (`application/octet-stream`, `application/x-gzip` for zlib, `application/x-bzip2`).
    public var offset = 0
    public var length = 0
    public var size = 0
    public var encoding = ""
    /// Hex digests of the stored and decoded data, with their algorithms.
    public var archivedChecksum: (style: String, hex: String)?
    public var extractedChecksum: (style: String, hex: String)?
}

public enum XAR {
    static let fixedHeaderSize = 28

    /// Whether `bytes` start with a XAR archive's magic (`xar!`): `false` for fewer than 4 bytes.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        XARHeaderRecord.hasMagic(bytes)
    }

    /// What's wrong with a header (``header(_:fileSize:maximumTOCSize:)``): each reader words it its own way.
    enum HeaderProblem: Error {
        case tooShort
        case magic(BytesError)
        /// A version other than 1, or a header shorter than its fixed fields.
        case version(Int, headerSize: Int)
        /// The TOC's compressed size past the file (or 0), or its size past the reader's limit (or 0).
        case tocSizes(compressed: Int, decoded: Int)
    }

    /// The header at the start of `head` (at least its fixed 28 bytes, or the archive is too short), checked: version 1,
    /// a header at least 28 bytes long, the compressed TOC within the file, its decoded size at most `maximumTOCSize`
    /// (both nonzero). Shared by `.xip`'s reader (64 MiB) and ``XARArchive``'s.
    static func header(_ head: RawSpan, fileSize: Int, maximumTOCSize: Int) throws(HeaderProblem) -> XARHeaderRecord {
        guard fileSize >= fixedHeaderSize, head.byteCount >= fixedHeaderSize else { throw .tooShort }
        var reader = AlignedBytesReader(head)
        let header: XARHeaderRecord
        do throws(BytesError) {
            header = try reader.read(XARHeaderRecord.self)
        } catch {
            throw .magic(error)
        }
        guard header.version == 1, header.headerSize >= fixedHeaderSize else { throw .version(header.version, headerSize: header.headerSize) }
        // The TOC's sizes are u64s from the file: nothing allocated past what the file holds, or the limit inflated.
        guard header.tocCompressedSize > 0, header.tocCompressedSize <= fileSize - header.headerSize,
              header.tocSize > 0, header.tocSize <= maximumTOCSize
        else { throw .tocSizes(compressed: header.tocCompressedSize, decoded: header.tocSize) }
        return header
    }

    /// The TOC's XML: its zlib stream decoded whole, exactly `size` bytes (the header's, checked against the reader's
    /// limit).
    static func tableOfContents(_ compressed: RawSpan, size: Int) throws(BytesError) -> [UInt8] {
        var decoder = try Decompressor(for: .deflate(.zlib))
        return try decoder.decompressAll(compressed, maximumSize: size, decodedSize: size)
    }

    /// The digest `style` names of `bytes` (`sha1`, `sha256`, `sha512`, `md5`: what `xar` and bsdtar write), or `nil`
    /// for one this doesn't compute.
    static func digest(_ style: String, _ bytes: RawSpan) -> [UInt8]? {
        guard let kind = XARDigest.Kind(style) else { return nil }
        var digest = XARDigest(kind)
        digest.update(bytes)
        return digest.finalize()
    }

    /// The TOC from its XML: the elements this reader uses, by their paths. Strict about the XML it reads (balanced
    /// tags, known entities) and silent about elements it doesn't use.
    package static func parseTableOfContents(_ xml: RawSpan) throws(AEAError) -> XARTableOfContents {
        var toc = XARTableOfContents()
        var file: XARFile?
        var checksum: (offset: Int, size: Int, style: String) = (0, 0, "")
        var signature: (offset: Int, size: Int, style: String, certificates: [[UInt8]]) = (0, 0, "", [])
        var inChecksum = false, inSignature = false
        var scanner = XMLScanner(xml)
        while let event = try scanner.next() {
            switch event {
            case let .start(path, style):
                switch path {
                case "xar/toc/checksum":
                    inChecksum = true
                    checksum = (0, 0, style ?? "")
                case "xar/toc/signature":
                    inSignature = true
                    signature = (0, 0, style ?? "", [])
                case "xar/toc/file": file = XARFile()
                case "xar/toc/file/data/encoding": file?.encoding = style ?? ""
                default: break
                }
            case let .text(path, text, style):
                switch path {
                case "xar/toc/checksum/offset": checksum.offset = try integer(text)
                case "xar/toc/checksum/size": checksum.size = try integer(text)
                case "xar/toc/signature/offset": signature.offset = try integer(text)
                case "xar/toc/signature/size": signature.size = try integer(text)
                case "xar/toc/signature/KeyInfo/X509Data/X509Certificate":
                    // In 64-character lines; strict otherwise (BytesBase64's decoder).
                    guard let der = try? Base64.decodedBytes(ignoringWhitespaceIn: text) else { throw .invalidArchive("a XAR certificate's Base64") }
                    signature.certificates.append(der)
                case "xar/toc/creation-time": toc.creationTime = time(text)
                case "xar/toc/file/name": file?.name = text
                case "xar/toc/file/type": file?.type = text
                case "xar/toc/file/data/offset": file?.offset = try integer(text)
                case "xar/toc/file/data/length": file?.length = try integer(text)
                case "xar/toc/file/data/size": file?.size = try integer(text)
                case "xar/toc/file/data/archived-checksum": file?.archivedChecksum = (style ?? "", text)
                case "xar/toc/file/data/extracted-checksum": file?.extractedChecksum = (style ?? "", text)
                default: break
                }
            case let .end(path):
                switch path {
                case "xar/toc/checksum":
                    inChecksum = false
                    toc.checksum = checksum
                case "xar/toc/signature":
                    inSignature = false
                    toc.signature = signature
                case "xar/toc/file":
                    if let file { toc.files.append(file) }
                    file = nil
                default: break
                }
            }
        }
        guard !inChecksum, !inSignature, file == nil else { throw .invalidArchive("the XAR TOC ends inside an element") }
        return toc
    }

    /// A non-negative decimal integer.
    static func integer(_ text: String) throws(AEAError) -> Int {
        var string = text
        string.makeContiguousUTF8() // `utf8Span` needs native, contiguous UTF-8.
        let bytes = string.utf8Span.span.bytes
        // Leading whitespace only, then at most 18 digits (the catalog's reader, `XARCatalog.decimal`).
        var start = 0
        while start < bytes.byteCount, XMLScanner.whitespace.contains(bytes.load(fromByteOffset: start, as: UInt8.self)) {
            start += 1
        }
        let digits = bytes.extracting(start...)
        guard digits.byteCount <= 18, let value = XARCatalog.decimal(digits) else { throw .invalidArchive("a XAR number: \(text)") }
        return Int(value)
    }

    /// Seconds since 1970 of a `creation-time` (`2026-10-16T17:24:05`, UTC) or a member's time (the same with `Z`), or
    /// `nil` for another form or a date that doesn't exist (February 31st). A leap second (`:60`) is accepted, as XAR's writer may produce one.
    public static func time(_ text: String) -> Int64? {
        var string = text
        string.makeContiguousUTF8() // `utf8Span` needs native, contiguous UTF-8.
        return time(string.utf8Span.span.bytes)
    }

    /// The same, from the TOC's bytes (the catalog's: no `String` per member).
    static func time(_ bytes: RawSpan) -> Int64? {
        var reader = AlignedBytesReader(bytes)
        do throws(BytesError) {
            let year = try reader.read(Int.self, asciiDigits: 4)
            try reader.expect(Byte(ascii: "-"))
            let month = try reader.read(Int.self, asciiDigits: 2)
            try reader.expect(Byte(ascii: "-"))
            let day = try reader.read(Int.self, asciiDigits: 2)
            try reader.expect(Byte(ascii: "T"))
            let hour = try reader.read(Int.self, asciiDigits: 2)
            try reader.expect(Byte(ascii: ":"))
            let minute = try reader.read(Int.self, asciiDigits: 2)
            try reader.expect(Byte(ascii: ":"))
            let second = try reader.read(Int.self, asciiDigits: 2)
            // Members' times end with `Z` (UTC, as `creation-time` is without one).
            if reader.remainingByteCount == 1 { try reader.expect(Byte(ascii: "Z")) }
            try reader.expectEnd()
            return try UTCDateTime(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second, allowingLeapSecond: true
            ).secondsSince1970
        } catch {
            return nil
        }
    }
}

/// One step of ``XMLScanner``: an element opened or closed, or its text, as ranges of the XML (nothing copied).
package struct XMLToken {
    package enum Kind { case start, text, end }
    package var kind = Kind.start
    /// The open elements, this one included (an element's own start and end; the element holding the text).
    package var depth = 0
    /// Start and end: the element's name in the XML.
    package var name: Range<Int> = 0..<0
    /// Text: as in the XML (references not replaced: ``hasReference``).
    package var text: Range<Int> = 0..<0
    /// Whether the text holds an `&` (``XMLScanner/unescape(_:into:)`` replaces its references).
    package var hasReference = false
    /// Start: attributes' values as in the XML, read up to the `style` attribute (as the scanner's other readers read
    /// them): XAR's `style` (encodings, checksums), `link` (hard links), `id` (files), `enctype` (base64 names).
    package var style: Range<Int>?
    package var link: Range<Int>?
    package var id: Range<Int>?
    package var enctype: Range<Int>?

    package init() {}
}

/// A minimal XML reader for XAR TOCs: elements (with their path from the root, slash-separated, and a `style`
/// attribute, the only one XAR's readers need), text, and the five predefined entities and character references.
/// Skips the declaration, comments, processing instructions, and DOCTYPE. Not a general XML parser: no namespaces
/// (a prefix stays in the name), CDATA is rejected.
///
/// Two ways to read: ``next(into:)``, tokens of ranges into the XML that allocate nothing (a XAR archive's catalog,
/// any number of members); and ``next()``, events with `String`s (the `.xip` TOC and property list readers).
///
/// The path is kept as bytes, a name appended when its element opens and cut back to its parent's length when it
/// closes, and made into a `String` only while it's at most ``maximumPathByteCount`` bytes (longer ones are reported as
/// `""`, which no reader matches): each event costs its own bytes and at most that much more. Built from the stack on
/// every event, a 511-byte TOC 40,000 elements deep took 42.8 s (review 2026-11-23 §1.8).
///
/// It reads a span of the XML, borrowed: tags and text are scanned 16 bytes at a time (`firstByteOffset`), markup's
/// ends found by substring search, and nothing is copied but the path and what an event returns (text is unescaped
/// into a copy only when it has an `&`).
package struct XMLScanner: ~Escapable {
    package enum Event {
        /// An element opened: its path, and its `style` attribute.
        case start(String, style: String?)
        /// An element's text (whitespace-only text between elements isn't reported), with its element's `style`.
        case text(String, String, style: String?)
        case end(String)
    }

    /// What's wrong with the XML.
    package struct Failure: Error {
        package let message: String
    }

    /// The longest path reported: the readers' deepest is 51 bytes (`xar/toc/signature/KeyInfo/X509Data/X509Certificate`).
    static var maximumPathByteCount: Int { 128 }
    /// XML's whitespace: space, tab, line feed, carriage return.
    static let whitespace = #asciiSet(" \t\n\r")

    private let bytes: RawSpan
    private var offset = 0
    /// The open elements' path, slash-separated.
    private var pathBytes: [UInt8] = []
    /// Per open element: where its name starts in ``pathBytes`` (its parent's path ends before it, and a slash), its name
    /// in the XML, and its `style`'s value in the XML.
    private var stack: [(nameStart: Int, name: Range<Int>, style: Range<Int>?)] = []
    /// A self-closed element's end is next.
    private var pendingEnd = false
    /// The element last reported ended is still on the stack (its end's path and depth were its own).
    private var pendingPop = false

    /// A scanner over `bytes`, the XML.
    @_lifetime(copy bytes)
    package init(_ bytes: RawSpan) {
        self.bytes = bytes
    }

    /// The current path, or `""` past ``maximumPathByteCount``.
    private var path: String {
        pathBytes.count <= Self.maximumPathByteCount ? String(decoding: pathBytes, as: UTF8.self) : ""
    }

    /// The byte at `index` in `bytes`.
    private static func byte(_ bytes: RawSpan, _ index: Int) -> UInt8 { bytes.load(fromByteOffset: index, as: UInt8.self) }

    /// The offset of the first whitespace byte in `bytes`.
    private static func firstSpace(in bytes: RawSpan) -> Int? {
        bytes.firstByteOffset(where: { $0.matching(whitespace) })
    }

    /// Whether `bytes` are all whitespace (or empty).
    private static func isAllSpace(_ bytes: RawSpan) -> Bool {
        for index in 0..<bytes.byteCount where !whitespace.contains(byte(bytes, index)) {
            return false
        }
        return true
    }

    /// The next event, with `String`s.
    package mutating func next() throws(AEAError) -> Event? {
        var token = XMLToken()
        do throws(Failure) {
            guard try next(into: &token) else { return nil }
            switch token.kind {
            case .start: return try .start(path, style: string(token.style))
            case .text: return try .text(path, string(token.text), style: string(stack.last?.style))
            case .end: return .end(path)
            }
        } catch {
            throw .invalidArchive(error.message)
        }
    }

    /// The XML's bytes in `range`, references replaced, as a `String`.
    private func string(_ range: Range<Int>?) throws(Failure) -> String? {
        guard let range else { return nil }
        return try string(range)
    }

    private func string(_ range: Range<Int>) throws(Failure) -> String {
        let raw = bytes.extracting(range)
        guard raw.firstByteOffset(where: { $0.matching(0x26) }) != nil else { return String(decoding: raw, as: UTF8.self) }
        var output: [UInt8] = []
        output.reserveCapacity(raw.byteCount)
        try Self.unescape(raw, into: &output)
        return String(decoding: output, as: UTF8.self)
    }

    /// The next token into `token`, or `false` at the XML's end (every element closed).
    package mutating func next(into token: inout XMLToken) throws(Failure) -> Bool {
        if pendingPop {
            pendingPop = false
            let top = stack.removeLast()
            pathBytes.removeSubrange(max(0, top.nameStart - 1)...)
        }
        if pendingEnd {
            pendingEnd = false
            return end(&token)
        }
        let bytes = bytes
        let count = bytes.byteCount
        while offset < count {
            if Self.byte(bytes, offset) != 0x3C { // Text up to the next tag.
                let start = offset
                offset = bytes.firstByteOffset(where: { $0.matching(0x3C) }, from: start) ?? count
                let raw = bytes.extracting(start..<offset)
                guard !Self.isAllSpace(raw) else { continue }
                guard !stack.isEmpty else { throw Failure(message: "XML text outside the root") }
                token.kind = .text
                token.depth = stack.count
                token.text = start..<offset
                token.hasReference = raw.firstByteOffset(where: { $0.matching(0x26) }) != nil
                return true
            }
            // A tag.
            guard offset + 1 < count else { throw Failure(message: "XML ends inside a tag") }
            let kind = Self.byte(bytes, offset + 1)
            if kind == 0x3F { // <?…?>
                try skip(past: "?>")
                continue
            }
            if kind == 0x21 { // <!-- … -->, <!DOCTYPE …>, <![CDATA[ (rejected)
                if offset + 3 < count, Self.byte(bytes, offset + 2) == 0x2D, Self.byte(bytes, offset + 3) == 0x2D {
                    try skip(past: "-->")
                } else if offset + 2 < count, Self.byte(bytes, offset + 2) == 0x5B {
                    throw Failure(message: "XML CDATA")
                } else {
                    try skip(past: ">")
                }
                continue
            }
            let start = offset
            try skip(past: ">")
            try element((start + 1)..<(offset - 1), &token) // Without < and >.
            return true
        }
        guard stack.isEmpty else { throw Failure(message: "XML ends inside an element") }
        return false
    }

    /// The innermost element's end (popped at the next call, so its path is still the current one).
    private mutating func end(_ token: inout XMLToken) -> Bool {
        token.kind = .end
        token.depth = stack.count
        token.name = stack[stack.count - 1].name
        pendingPop = true
        return true
    }

    /// A tag's token: `range` is its bytes without `<` and `>`.
    private mutating func element(_ range: Range<Int>, _ token: inout XMLToken) throws(Failure) {
        let bytes = bytes
        var tag = bytes.extracting(range)
        if tag.byteCount > 0, Self.byte(tag, 0) == 0x2F { // </name>
            let rest = tag.extracting(droppingFirst: 1)
            let name = rest.extracting(first: Self.firstSpace(in: rest) ?? rest.byteCount)
            guard let top = stack.last, pathBytes.span.bytes.extracting(droppingFirst: top.nameStart).bytesEqual(name) else {
                // A name too long to be one the readers know is cut short in the message.
                let shown = name.extracting(first: min(name.byteCount, Self.maximumPathByteCount))
                throw Failure(message: "XML end tag \(String(decoding: shown, as: UTF8.self)) doesn't match")
            }
            _ = end(&token)
            return
        }
        let selfClosing = tag.byteCount > 0 && Self.byte(tag, tag.byteCount - 1) == 0x2F
        if selfClosing { tag = tag.extracting(droppingLast: 1) }
        let nameEnd = Self.firstSpace(in: tag) ?? tag.byteCount
        guard nameEnd > 0 else { throw Failure(message: "an XML element without a name") }
        token.kind = .start
        token.name = range.lowerBound..<(range.lowerBound + nameEnd)
        token.style = nil
        token.link = nil
        token.id = nil
        token.enctype = nil
        try Self.attributes(bytes, (range.lowerBound + nameEnd)..<(range.lowerBound + tag.byteCount), &token)
        if !stack.isEmpty { pathBytes.append(0x2F) }
        stack.append((pathBytes.count, token.name, token.style))
        pathBytes.append(copying: tag.extracting(first: nameEnd))
        token.depth = stack.count
        pendingEnd = selfClosing
    }

    /// The attributes in `range` of the XML, up to and including `style` (later ones aren't read, as the String
    /// readers never did): their values' ranges into `token`.
    private static func attributes(_ bytes: RawSpan, _ range: Range<Int>, _ token: inout XMLToken) throws(Failure) {
        let count = range.upperBound
        var index = range.lowerBound
        while index < count {
            while index < count, whitespace.contains(byte(bytes, index)) {
                index += 1
            }
            let nameStart = index
            while index < count, byte(bytes, index) != 0x3D, !whitespace.contains(byte(bytes, index)) {
                index += 1
            }
            let attributeName = bytes.extracting(nameStart..<index)
            while index < count, whitespace.contains(byte(bytes, index)) || byte(bytes, index) == 0x3D {
                index += 1
            }
            guard index < count else { break }
            let quote = byte(bytes, index)
            guard quote == 0x22 || quote == 0x27 else { throw Failure(message: "an XML attribute without quotes") }
            index += 1
            guard let valueEnd = bytes.firstByteOffset(where: { $0.matching(quote) }, from: index), valueEnd < count else {
                throw Failure(message: "an XML attribute without its closing quote")
            }
            let value = index..<valueEnd
            index = valueEnd + 1
            if attributeName.bytesEqual(("style" as StaticString).bytes) {
                token.style = value
                return
            } else if attributeName.bytesEqual(("link" as StaticString).bytes) {
                token.link = value
            } else if attributeName.bytesEqual(("id" as StaticString).bytes) {
                token.id = value
            } else if attributeName.bytesEqual(("enctype" as StaticString).bytes) {
                token.enctype = value
            }
        }
    }

    /// Moves past the next `terminator` (the end of markup the scanner skips).
    private mutating func skip(past terminator: StaticString) throws(Failure) {
        let needle = terminator.bytes
        guard let found = bytes.firstByteOffset(of: needle, from: offset) else { throw Failure(message: "XML ends inside markup") }
        offset = found + needle.byteCount
    }

    /// `raw` with entity and character references replaced, appended to `output`.
    package static func unescape(_ raw: RawSpan, into output: inout [UInt8]) throws(Failure) {
        guard var reference = raw.firstByteOffset(where: { $0.matching(0x26) }) else {
            output.append(copying: raw)
            return
        }
        var index = 0
        while true {
            output.append(copying: raw.extracting(index..<reference))
            guard let end = raw.firstByteOffset(where: { $0.matching(0x3B) }, from: reference) else {
                throw Failure(message: "an XML reference without ;")
            }
            let entity = raw.extracting((reference + 1)..<end)
            if entity.bytesEqual(("amp" as StaticString).bytes) {
                output.append(0x26)
            } else if entity.bytesEqual(("lt" as StaticString).bytes) {
                output.append(0x3C)
            } else if entity.bytesEqual(("gt" as StaticString).bytes) {
                output.append(0x3E)
            } else if entity.bytesEqual(("quot" as StaticString).bytes) {
                output.append(0x22)
            } else if entity.bytesEqual(("apos" as StaticString).bytes) {
                output.append(0x27)
            } else {
                guard let scalar = characterReference(entity) else {
                    throw Failure(message: "an XML reference &\(String(decoding: entity, as: UTF8.self));")
                }
                let encoded = scalar.utf8
                // A scalar is at most 4 UTF-8 bytes.
                for index in 0..<encoded.count {
                    output.append(encoded[index])
                }
            }
            index = end + 1
            guard let next = raw.firstByteOffset(where: { $0.matching(0x26) }, from: index) else { break }
            reference = next
        }
        output.append(copying: raw.extracting(droppingFirst: index))
    }

    /// The scalar a character reference (`#123`, `#x1F`) names, or `nil`.
    private static func characterReference(_ entity: RawSpan) -> Unicode.Scalar? {
        guard entity.byteCount >= 2, byte(entity, 0) == 0x23 else { return nil }
        let hexadecimal = byte(entity, 1) == 0x78
        // As `UInt32(_:radix:)` read them before (2026-12-12 review): a sign, any number of leading zeros, and a
        // negative only when it's zero. Past 8 significant digits the value is past any scalar (or `UInt32`).
        var digits = entity.extracting(droppingFirst: hexadecimal ? 2 : 1)
        guard digits.byteCount > 0 else { return nil }
        let sign = byte(digits, 0)
        let negative = sign == 0x2D
        if negative || sign == 0x2B { digits = digits.extracting(droppingFirst: 1) }
        guard digits.byteCount > 0 else { return nil }
        var significant = 0
        while significant < digits.byteCount - 1, byte(digits, significant) == 0x30 {
            significant += 1
        }
        guard digits.byteCount - significant <= 8 else { return nil }
        var value: UInt32 = 0
        for index in 0..<digits.byteCount {
            let byte = byte(digits, index)
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x61...0x66 where hexadecimal: digit = UInt32(byte - 0x61 + 10)
            case 0x41...0x46 where hexadecimal: digit = UInt32(byte - 0x41 + 10)
            default: return nil
            }
            value = value &* (hexadecimal ? 16 : 10) &+ digit
        }
        guard !negative || value == 0 else { return nil }
        return Unicode.Scalar(value)
    }
}
