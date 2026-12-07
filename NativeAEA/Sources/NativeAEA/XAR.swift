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
        let trimmed = text.utf8.drop { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        guard !trimmed.isEmpty, trimmed.count <= 18, trimmed.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw .invalidArchive("a XAR number: \(text)")
        }
        return trimmed.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }

    /// Seconds since 1970 of a `creation-time` (`2026-10-16T17:24:05`, UTC), or `nil` for another form or a date
    /// that doesn't exist (February 31st). A leap second (`:60`) is accepted, as XAR's writer may produce one.
    public static func time(_ text: String) -> Int64? {
        var string = text
        string.makeContiguousUTF8() // `utf8Span` needs native, contiguous UTF-8.
        var reader = AlignedBytesReader(string.utf8Span.span.bytes)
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
            try reader.expectEnd()
            return try UTCDateTime(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second, allowingLeapSecond: true
            ).secondsSince1970
        } catch {
            return nil
        }
    }
}

/// A minimal XML reader for XAR TOCs: elements (with their path from the root, slash-separated, and a `style`
/// attribute, the only one XAR's readers need), text, and the five predefined entities and character references.
/// Skips the declaration, comments, processing instructions, and DOCTYPE. Not a general XML parser: no namespaces
/// (a prefix stays in the name), CDATA is rejected.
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

    /// The longest path reported: the readers' deepest is 51 bytes (`xar/toc/signature/KeyInfo/X509Data/X509Certificate`).
    static var maximumPathByteCount: Int { 128 }
    /// XML's whitespace: space, tab, line feed, carriage return.
    static let whitespace = #asciiSet(" \t\n\r")

    private let bytes: RawSpan
    private var offset = 0
    /// The open elements' path, slash-separated.
    private var pathBytes: [UInt8] = []
    /// Per open element: where its name starts in ``pathBytes`` (its parent's path ends before it, and a slash), and its
    /// `style`.
    private var stack: [(nameStart: Int, style: String?)] = []
    private var pendingEnd = false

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

    /// Closes the innermost element: its path, then the path cut back to its parent's.
    private mutating func close() -> Event {
        let ended = path
        let top = stack.removeLast()
        pathBytes.removeSubrange(max(0, top.nameStart - 1)...)
        return .end(ended)
    }

    package mutating func next() throws(AEAError) -> Event? {
        if pendingEnd {
            pendingEnd = false
            return close()
        }
        let bytes = bytes
        let count = bytes.byteCount
        while offset < count {
            if Self.byte(bytes, offset) != 0x3C { // Text up to the next tag.
                let start = offset
                offset = bytes.firstByteOffset(where: { $0.matching(0x3C) }, from: start) ?? count
                let raw = bytes.extracting(start..<offset)
                guard !Self.isAllSpace(raw) else { continue }
                guard let top = stack.last else { throw .invalidArchive("XML text outside the root") }
                return try .text(path, Self.unescape(raw), style: top.style)
            }
            // A tag.
            guard offset + 1 < count else { throw .invalidArchive("XML ends inside a tag") }
            let kind = Self.byte(bytes, offset + 1)
            if kind == 0x3F { // <?…?>
                try skip(past: "?>")
                continue
            }
            if kind == 0x21 { // <!-- … -->, <!DOCTYPE …>, <![CDATA[ (rejected)
                if offset + 3 < count, Self.byte(bytes, offset + 2) == 0x2D, Self.byte(bytes, offset + 3) == 0x2D {
                    try skip(past: "-->")
                } else if offset + 2 < count, Self.byte(bytes, offset + 2) == 0x5B {
                    throw .invalidArchive("XML CDATA")
                } else {
                    try skip(past: ">")
                }
                continue
            }
            let start = offset
            try skip(past: ">")
            return try element(bytes.extracting((start + 1)..<(offset - 1))) // Without < and >.
        }
        guard stack.isEmpty else { throw .invalidArchive("XML ends inside an element") }
        return nil
    }

    private mutating func element(_ tag: RawSpan) throws(AEAError) -> Event {
        var tag = tag
        if tag.byteCount > 0, Self.byte(tag, 0) == 0x2F { // </name>
            let rest = tag.extracting(droppingFirst: 1)
            let name = rest.extracting(first: Self.firstSpace(in: rest) ?? rest.byteCount)
            guard let top = stack.last, pathBytes.span.bytes.extracting(droppingFirst: top.nameStart).bytesEqual(name) else {
                // A name too long to be one the readers know is cut short in the message.
                let shown = name.extracting(first: min(name.byteCount, Self.maximumPathByteCount))
                throw .invalidArchive("XML end tag \(String(decoding: shown, as: UTF8.self)) doesn't match")
            }
            return close()
        }
        let selfClosing = tag.byteCount > 0 && Self.byte(tag, tag.byteCount - 1) == 0x2F
        if selfClosing { tag = tag.extracting(droppingLast: 1) }
        let nameEnd = Self.firstSpace(in: tag) ?? tag.byteCount
        guard nameEnd > 0 else { throw .invalidArchive("an XML element without a name") }
        let style = try Self.attribute("style", in: tag.extracting(droppingFirst: nameEnd))
        if !stack.isEmpty { pathBytes.append(0x2F) }
        stack.append((pathBytes.count, style))
        pathBytes.append(copying: tag.extracting(first: nameEnd))
        pendingEnd = selfClosing
        return .start(path, style: style)
    }

    /// The value of attribute `name`, unescaped, if the tag has it.
    private static func attribute(_ name: StaticString, in bytes: RawSpan) throws(AEAError) -> String? {
        let count = bytes.byteCount
        var index = 0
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
            guard quote == 0x22 || quote == 0x27 else { throw .invalidArchive("an XML attribute without quotes") }
            index += 1
            guard let valueEnd = bytes.firstByteOffset(where: { $0.matching(quote) }, from: index) else {
                throw .invalidArchive("an XML attribute without its closing quote")
            }
            let value = bytes.extracting(index..<valueEnd)
            index = valueEnd + 1
            if attributeName.bytesEqual(name.bytes) { return try unescape(value) }
        }
        return nil
    }

    /// Moves past the next `terminator` (the end of markup the scanner skips).
    private mutating func skip(past terminator: StaticString) throws(AEAError) {
        let needle = terminator.bytes
        guard let found = bytes.firstByteOffset(of: needle, from: offset) else { throw .invalidArchive("XML ends inside markup") }
        offset = found + needle.byteCount
    }

    /// Text with entity and character references replaced: copied only when it has an `&`.
    private static func unescape(_ raw: RawSpan) throws(AEAError) -> String {
        guard var reference = raw.firstByteOffset(where: { $0.matching(0x26) }) else { return String(decoding: raw, as: UTF8.self) }
        var output: [UInt8] = []
        output.reserveCapacity(raw.byteCount)
        var index = 0
        while true {
            output.append(copying: raw.extracting(index..<reference))
            guard let end = raw.firstByteOffset(where: { $0.matching(0x3B) }, from: reference) else {
                throw .invalidArchive("an XML reference without ;")
            }
            let entity = String(decoding: raw.extracting((reference + 1)..<end), as: UTF8.self)
            switch entity {
            case "amp": output.append(0x26)
            case "lt": output.append(0x3C)
            case "gt": output.append(0x3E)
            case "quot": output.append(0x22)
            case "apos": output.append(0x27)
            default:
                let scalarValue: UInt32? = if entity.hasPrefix("#x") { UInt32(entity.dropFirst(2), radix: 16) }
                else if entity.hasPrefix("#") { UInt32(entity.dropFirst(), radix: 10) } else { nil }
                guard let scalarValue, let scalar = Unicode.Scalar(scalarValue) else { throw .invalidArchive("an XML reference &\(entity);") }
                output.append(contentsOf: String(Character(scalar)).utf8)
            }
            index = end + 1
            guard let next = raw.firstByteOffset(where: { $0.matching(0x26) }, from: index) else { break }
            reference = next
        }
        output.append(copying: raw.extracting(droppingFirst: index))
        return String(decoding: output, as: UTF8.self)
    }
}
