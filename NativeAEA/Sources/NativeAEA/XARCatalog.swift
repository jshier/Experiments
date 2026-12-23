import Bytes
import BytesBase64
import BytesCrypto
import Disk

// A XAR archive's table of contents read once into a flat catalog: a record per `<file>` element (in the TOC's order,
// each record's parent an earlier one), a record per extended attribute (`<ea>`), and one byte arena for names, link
// targets, encodings' names, and checksums. Nothing per member is allocated but the records' and the arena's growth;
// the catalog's memory is charged against a limit as it grows (a TOC of `<file/>`s compresses ~1000:1, and a record is
// larger than its XML: review 2026-12-12, H1).

/// A checksum's state while its bytes go by: the styles `xar` and bsdtar write.
struct XARDigest {
    enum Kind: UInt8, Sendable {
        case sha1, sha256, sha512, md5

        /// The style a checksum element names (`sha1`, …; ASCII case ignored), or `nil` for another.
        init?(_ style: String) {
            var style = style
            style.makeContiguousUTF8()
            self.init(style: style.utf8Span.span.bytes)
        }

        init?(style: RawSpan) {
            func equals(_ name: StaticString) -> Bool {
                guard style.byteCount == name.utf8CodeUnitCount else { return false }
                let bytes = name.bytes
                for index in 0..<style.byteCount {
                    let byte = style.byte(at: index)
                    // ASCII letters to lowercase.
                    guard (byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte) == bytes.byte(at: index) else { return false }
                }
                return true
            }
            if equals("sha1") {
                self = .sha1
            } else if equals("sha256") {
                self = .sha256
            } else if equals("sha512") {
                self = .sha512
            } else if equals("md5") {
                self = .md5
            } else {
                return nil
            }
        }

        var byteCount: Int {
            switch self {
            case .sha1: 20
            case .sha256: 32
            case .sha512: 64
            case .md5: 16
            }
        }
    }

    private enum State {
        case sha1(SHA1)
        case sha256(SHA256)
        case sha512(SHA512)
        case md5(MD5)
    }

    private var state: State

    init(_ kind: Kind) {
        state = switch kind {
        case .sha1: .sha1(SHA1())
        case .sha256: .sha256(SHA256())
        case .sha512: .sha512(SHA512())
        case .md5: .md5(MD5())
        }
    }

    mutating func update(_ bytes: RawSpan) {
        switch state {
        case var .sha1(hash):
            hash.update(bytes)
            state = .sha1(hash)
        case var .sha256(hash):
            hash.update(bytes)
            state = .sha256(hash)
        case var .sha512(hash):
            hash.update(bytes)
            state = .sha512(hash)
        case var .md5(hash):
            hash.update(bytes)
            state = .md5(hash)
        }
    }

    /// The digest into `digest`'s first bytes: how many.
    private mutating func finalize(into digest: inout MutableRawSpan) -> Int {
        switch state {
        case var .sha1(hash):
            hash.finalize(into: &digest)
            return 20
        case var .sha256(hash):
            hash.finalize(into: &digest)
            return 32
        case var .sha512(hash):
            hash.finalize(into: &digest)
            return 64
        case var .md5(hash):
            hash.finalize(into: &digest)
            return 16
        }
    }

    /// Whether the digest is `expected` (compared in constant time; no allocation).
    mutating func finalize(matching expected: RawSpan) -> Bool {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        let count = finalize(into: &bytes)
        guard count == expected.byteCount else { return false }
        return constantTimeEquals(bytes.bytes.extracting(0..<count), expected)
    }

    /// The digest, as an array (the TOC's, once per archive).
    mutating func finalize() -> [UInt8] {
        var digest = InlineArray<64, UInt8>(repeating: 0)
        var span = digest.mutableSpan
        var bytes = MutableRawSpan(mutating: &span)
        let count = finalize(into: &bytes)
        return [UInt8](copying: bytes.bytes.extracting(0..<count))
    }
}

/// How a member's data is stored (`<encoding style=…>`).
enum XAREncoding: UInt8, Sendable {
    /// `application/octet-stream`, or no encoding element: as is.
    case none
    /// `application/x-gzip`: zlib (as `xar` writes it), or gzip by its magic.
    case gzip
    /// `application/x-bzip2`.
    case bzip2
    /// `application/x-lzma`: LZMA_Alone (bsdtar's), or xz by its magic (Apple's `xar`).
    case lzma
    /// `application/x-xz`.
    case xz
    /// Another: refused when the member is read, with its name.
    case unknown

    init(style: RawSpan) {
        func equals(_ name: StaticString) -> Bool { style.bytesEqual(name.bytes) }
        if equals("application/octet-stream") {
            self = .none
        } else if equals("application/x-gzip") {
            self = .gzip
        } else if equals("application/x-bzip2") {
            self = .bzip2
        } else if equals("application/x-lzma") {
            self = .lzma
        } else if equals("application/x-xz") {
            self = .xz
        } else {
            self = .unknown
        }
    }
}

/// Bytes in the catalog's arena.
struct XARText: Sendable {
    var start: Int32 = 0
    var count: Int32 = 0
}

/// A checksum element: its style, and its digest (decoded from hex) in the arena.
struct XARChecksumRef: Sendable {
    /// `nil`: no checksum, or a style this doesn't compute (not checked, as `xip`'s reader leaves them: ``unknownStyle``).
    var kind: XARDigest.Kind?
    /// The style, when it's one this doesn't compute.
    var unknownStyle = XARText()
    var digest = XARText()
}

/// A member's data, or an extended attribute's: where in the heap, how encoded, what it decodes to, its checksums.
struct XARDataRef: Sendable {
    var offset = 0
    var length = 0
    var size = 0
    var encoding = XAREncoding.none
    /// The encoding's style, for messages (empty without an encoding element).
    var encodingName = XARText()
    var archived = XARChecksumRef()
    var extracted = XARChecksumRef()
}

/// A member's kind (`<type>`).
public enum XAREntryKind: UInt8, Sendable {
    case file, directory, symbolicLink, hardLink, fifo, characterDevice, blockDevice, socket, other
}

/// What's wrong with one member: it fails (and the members beneath it fail with it, their folder never made), the
/// others are extracted.
enum XARProblem: UInt8, Sendable {
    case none
    /// No name, an empty one, `.`, `..`, or one holding `/` or NUL.
    case invalidName
    /// Its path is past `PATH_MAX`.
    case pathTooLong
    /// A hard link to an id no original has (or several have).
    case missingOriginal
    /// A hard link to an id two originals have.
    case duplicateID
    /// A hard link to an original that isn't a file (a folder, a symbolic link).
    case originalNotAFile
    /// Its data, or an attribute's, isn't within the heap.
    case outsideHeap
    /// A checksum's digest isn't hexadecimal, or is too long.
    case invalidChecksum
    /// A field that isn't a number, or out of range.
    case invalidField
}

/// One member (`<file>`).
struct XARRecord: Sendable {
    /// Its folder: an earlier record, or -1 at the top.
    var parent: Int32 = -1
    var kind = XAREntryKind.other
    var problem = XARProblem.none
    /// A hard link's original (`link="original"`), and one some link names (planned `hardLinked`).
    var isOriginal = false
    var isReferenced = false
    var name = XARText()
    /// Its path's bytes: its folders' names, slashes, and its own.
    var pathLength: Int32 = 0
    /// A symbolic link's target.
    var target = XARText()
    var mode: UInt16?
    var uid: UInt32?
    var gid: UInt32?
    var modification: Int64?
    var access: Int64?
    var flags: UInt32 = 0
    /// Its `id` attribute, and a hard link's `link` (the original's id).
    var id: UInt64 = 0
    var linkID: UInt64 = 0
    /// A hard link's original, resolved: a record; and an original's place among the referenced ones.
    var original: Int32 = -1
    var ordinal: Int32 = -1
    /// A device's major and minor numbers (`makedev`'s).
    var device: UInt64?
    var data: XARDataRef?
    /// Its extended attributes in ``XARCatalog/attributes``.
    var attributes: Range<Int32> = 0..<0
}

/// One extended attribute (`<ea>`) of a member.
struct XARAttribute: Sendable {
    var owner: Int32
    var name = XARText()
    var data = XARDataRef()
}

/// A TOC's members, read once.
struct XARCatalog: Sendable {
    var records: [XARRecord] = []
    var attributes: [XARAttribute] = []
    var arena: [UInt8] = []
    /// The TOC's checksum: its style (`nil` for one this can't compute, `styleName` holds it), and its place in the heap.
    var checksum: (kind: XARDigest.Kind?, styleName: String, offset: Int, size: Int)?
    /// Referenced originals (hard links' targets): their count, each record's ``XARRecord/ordinal`` below it.
    var referencedOriginals = 0

    /// The deepest elements read: 512 folders and the elements around and inside a member (`xar`, `toc`, `data`, its
    /// fields). A path of more components than `PATH_MAX / 2` can't be made.
    static let maximumDepth = 520

    @_lifetime(borrow self)
    func text(_ text: XARText) -> RawSpan {
        arena.span.bytes.extracting(Int(text.start)..<Int(text.start + text.count))
    }

    /// The record's path, as UTF-8 (for messages and listings: extraction keeps paths as bytes).
    func path(of index: Int) -> String {
        var bytes: [UInt8] = []
        appendPath(of: index, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Appends the record's path: its folders' names from the top, then its own.
    func appendPath(of index: Int, to bytes: inout [UInt8]) {
        var chain: [Int32] = []
        var record = Int32(index)
        while record >= 0 {
            chain.append(record)
            record = records[Int(record)].parent
        }
        for (position, record) in chain.reversed().enumerated() {
            if position > 0 { bytes.append(0x2F) }
            bytes.append(copying: text(records[Int(record)].name))
        }
    }

    /// A member's own problems, as extraction meets them (``XARArchive/verify()`` checks the same): its name and
    /// fields, its attributes' names, a hard link's original. Its data isn't read. Errors name no member.
    func check(_ index: Int) throws(XARError) {
        let record = records[index]
        try record.problem.check()
        for attribute in record.attributes {
            let name = text(attributes[Int(attribute)].name)
            guard name.byteCount > 0, name.firstByteOffset(where: { $0.matching(0) }) == nil else {
                throw .invalidArchive("extended attribute's name")
            }
        }
        if record.kind == .hardLink, !record.isOriginal, record.original >= 0, records[Int(record.original)].problem != .none {
            throw .invalidArchive("hard link (its original fails)")
        }
    }

    /// The data's size as far as its stored bytes can expand to it (review 2026-12-12, M7): stored bytes are what
    /// they are, deflate expands ~1,032:1, and the others are believed up to a mebibyte per stored byte. For progress:
    /// decoding holds the data to its TOC's size exactly.
    static func plausibleSize(_ data: XARDataRef) -> Int {
        let expansion = switch data.encoding {
        case .none: 1
        case .gzip: 1_032
        case .bzip2, .lzma, .xz, .unknown: 1 << 20
        }
        let (bound, overflow) = data.length.multipliedReportingOverflow(by: expansion)
        return overflow ? data.size : min(data.size, bound)
    }

    /// Whether `range` of the heap (`heapSize` bytes) holds the data.
    static func isWithinHeap(_ data: XARDataRef, heapSize: Int) -> Bool {
        data.offset >= 0 && data.length >= 0 && data.size >= 0 && data.length <= heapSize && data.offset <= heapSize - data.length
    }
}

// MARK: Parsing

extension XARCatalog {
    /// The element a parser is in, by depth.
    private enum Element: UInt8 {
        case other, xar, toc, tocChecksum, creationTime, file, name, type, mode, uid, gid, atime, mtime, flags, ea, data, link, device,
             major, minor, offset, length, size, encoding, archivedChecksum, extractedChecksum
    }

    /// The catalog of the TOC `xml`, whose members' data must be within `heapSize` bytes; its memory at most
    /// `maximumByteCount`.
    ///
    /// - Throws: ``XARError/invalidArchive(_:)`` for XML that doesn't scan, elements nested past ``maximumDepth``, or a
    ///   TOC that isn't one (no `xar`/`toc`); ``XARError/limitExceeded(_:)`` past `maximumByteCount`. A member's own
    ///   problems fail only it (``XARRecord/problem``).
    static func parse(_ xml: RawSpan, heapSize: Int, maximumByteCount: Int) throws(XARError) -> XARCatalog {
        var catalog = XARCatalog()
        var scanner = XMLScanner(xml)
        var token = XMLToken()
        var elements: [Element] = []
        elements.reserveCapacity(64)
        // The open members (records), innermost last, and the open attribute (`<ea>`), if any.
        var members: [Int32] = []
        var attribute: Int32 = -1
        // Whether attributes were met out of their member's order (a member's after a nested member's): sorted after.
        var attributesInterleaved = false
        var tocChecksum: (style: Range<Int>?, offset: Int, size: Int)?
        var nameIsBase64 = false
        var sawTOC = false
        // The catalog's bytes, checked as it grows.
        let recordSize = MemoryLayout<XARRecord>.stride, attributeSize = MemoryLayout<XARAttribute>.stride
        func checkBudget(_ catalog: XARCatalog) throws(XARError) {
            let used = catalog.records.count &* recordSize &+ catalog.attributes.count &* attributeSize &+ catalog.arena.count
            guard used <= maximumByteCount else { throw .limitExceeded("table of contents") }
        }

        while true {
            do throws(XMLScanner.Failure) {
                guard try scanner.next(into: &token) else { break }
            } catch {
                throw .invalidArchive("XAR TOC: \(error.message)")
            }
            switch token.kind {
            case .start:
                guard token.depth <= maximumDepth else { throw .invalidArchive("XAR TOC nested past \(maximumDepth) elements") }
                let parent = elements.last
                let name = xml.extracting(token.name)
                func `is`(_ literal: StaticString) -> Bool { name.bytesEqual(literal.bytes) }
                var element = Element.other
                switch parent {
                case nil: if `is`("xar") { element = .xar }
                case .xar?: if `is`("toc") {
                        element = .toc
                        sawTOC = true
                    }
                case .toc?:
                    if `is`("file") {
                        element = .file
                    } else if `is`("checksum") {
                        element = .tocChecksum
                        tocChecksum = (token.style, 0, 0)
                    }
                case .tocChecksum?:
                    if `is`("offset") { element = .offset } else if `is`("size") { element = .size }
                case .file?:
                    if `is`("file") {
                        element = .file
                    } else if `is`("name") {
                        element = .name
                        nameIsBase64 = token.enctype.map { xml.extracting($0).bytesEqual(("base64" as StaticString).bytes) } ?? false
                        let record = Int(members[members.count - 1])
                        catalog.records[record].name = XARText(start: Int32(catalog.arena.count), count: 0)
                    } else if `is`("type") {
                        element = .type
                        if let link = token.link {
                            let record = Int(members[members.count - 1])
                            let value = xml.extracting(link)
                            if value.bytesEqual(("original" as StaticString).bytes) {
                                catalog.records[record].isOriginal = true
                            } else if let id = Self.decimal(value), id > 0 {
                                catalog.records[record].linkID = id
                            } else {
                                catalog.records[record].problem = .missingOriginal
                            }
                        }
                    } else if `is`("mode") {
                        element = .mode
                    } else if `is`("uid") {
                        element = .uid
                    } else if `is`("gid") {
                        element = .gid
                    } else if `is`("mtime") {
                        element = .mtime
                    } else if `is`("atime") {
                        element = .atime
                    } else if `is`("flags") {
                        element = .flags
                    } else if `is`("link") {
                        element = .link
                        let record = Int(members[members.count - 1])
                        catalog.records[record].target = XARText(start: Int32(catalog.arena.count), count: 0)
                    } else if `is`("device") {
                        element = .device
                        catalog.records[Int(members[members.count - 1])].device = 0
                    } else if `is`("data") {
                        element = .data
                        catalog.records[Int(members[members.count - 1])].data = XARDataRef()
                    } else if `is`("ea") {
                        element = .ea
                        let owner = members[members.count - 1]
                        if let last = catalog.attributes.last, last.owner != owner, catalog.records[Int(owner)].attributes.count > 0 {
                            attributesInterleaved = true
                        }
                        catalog.attributes.append(XARAttribute(owner: owner))
                        attribute = Int32(catalog.attributes.count - 1)
                        try checkBudget(catalog)
                    }
                case .flags?:
                    let record = Int(members[members.count - 1])
                    catalog.records[record].flags |= Self.flag(name)
                case .device?:
                    if `is`("major") { element = .major } else if `is`("minor") { element = .minor }
                case .data?, .ea?:
                    if `is`("offset") {
                        element = .offset
                    } else if `is`("length") {
                        element = .length
                    } else if `is`("size") {
                        element = .size
                    } else if `is`("encoding") {
                        element = .encoding
                        let style = xml.extracting(token.style ?? 0..<0)
                        let text = XARText(start: Int32(catalog.arena.count), count: Int32(style.byteCount))
                        catalog.arena.append(copying: style)
                        try checkBudget(catalog)
                        let encoding = XAREncoding(style: style)
                        catalog.modifyData(parent == .data, members: members, attribute: attribute) { data in
                            data.encoding = encoding
                            data.encodingName = text
                        }
                    } else if `is`("archived-checksum") || `is`("extracted-checksum") {
                        element = `is`("archived-checksum") ? .archivedChecksum : .extractedChecksum
                        let kind = token.style.flatMap { XARDigest.Kind(style: xml.extracting($0)) }
                        var unknownStyle = XARText()
                        if kind == nil, let style = token.style {
                            unknownStyle = XARText(start: Int32(catalog.arena.count), count: Int32(style.count))
                            catalog.arena.append(copying: xml.extracting(style))
                            try checkBudget(catalog)
                        }
                        let reference = XARChecksumRef(kind: kind, unknownStyle: unknownStyle, digest: XARText(start: Int32(catalog.arena.count), count: 0))
                        let archived = element == .archivedChecksum
                        catalog.modifyData(parent == .data, members: members, attribute: attribute) { data in
                            if archived { data.archived = reference } else { data.extracted = reference }
                        }
                    } else if parent == .ea, `is`("name") {
                        element = .name
                        // Its own encoding, not the last name's.
                        nameIsBase64 = token.enctype.map { xml.extracting($0).bytesEqual(("base64" as StaticString).bytes) } ?? false
                        catalog.attributes[Int(attribute)].name = XARText(start: Int32(catalog.arena.count), count: 0)
                    }
                default: break
                }
                if element == .file {
                    var record = XARRecord()
                    record.parent = members.last ?? -1
                    if let id = token.id { record.id = Self.decimal(xml.extracting(id)) ?? 0 }
                    catalog.records.append(record)
                    members.append(Int32(catalog.records.count - 1))
                    try checkBudget(catalog)
                }
                elements.append(element)
            case .text:
                guard let element = elements.last else { continue }
                let parent = elements.count >= 2 ? elements[elements.count - 2] : .other
                let raw = xml.extracting(token.text)
                switch element {
                case .name:
                    // Escaped, or base64 (older `xar`'s names that aren't valid XML text): decoded into the arena.
                    let start = catalog.arena.count
                    try rethrowing(as: { XARError.invalidArchive("XAR TOC: \($0.message)") }) { () throws(XMLScanner.Failure) in
                        try XMLScanner.unescape(raw, into: &catalog.arena)
                    }
                    if nameIsBase64 {
                        let encoded = String(decoding: catalog.arena[start...], as: UTF8.self)
                        catalog.arena.removeSubrange(start...)
                        if let decoded = try? Base64.decodedBytes(ignoringWhitespaceIn: encoded) {
                            catalog.arena.append(contentsOf: decoded)
                        } else if parent == .file {
                            catalog.records[Int(members[members.count - 1])].problem = .invalidName
                        }
                    }
                    try checkBudget(catalog)
                    let added = Int32(catalog.arena.count - start)
                    if parent == .ea {
                        catalog.attributes[Int(attribute)].name.count += added
                    } else {
                        catalog.records[Int(members[members.count - 1])].name.count += added
                    }
                case .link:
                    let start = catalog.arena.count
                    try rethrowing(as: { XARError.invalidArchive("XAR TOC: \($0.message)") }) { () throws(XMLScanner.Failure) in
                        try XMLScanner.unescape(raw, into: &catalog.arena)
                    }
                    try checkBudget(catalog)
                    catalog.records[Int(members[members.count - 1])].target.count += Int32(catalog.arena.count - start)
                case .type:
                    let record = Int(members[members.count - 1])
                    catalog.records[record].kind = Self.kind(Self.trimmed(raw))
                case .mode:
                    let record = Int(members[members.count - 1])
                    if let mode = Self.octal(Self.trimmed(raw)), mode <= 0o7777 {
                        catalog.records[record].mode = UInt16(mode)
                    } else {
                        catalog.records[record].problem = .invalidField
                    }
                case .uid, .gid:
                    let record = Int(members[members.count - 1])
                    guard let value = Self.decimal(Self.trimmed(raw)), value <= UInt64(UInt32.max) else {
                        catalog.records[record].problem = .invalidField
                        continue
                    }
                    if element == .uid { catalog.records[record].uid = UInt32(value) } else { catalog.records[record].gid = UInt32(value) }
                case .mtime, .atime:
                    let record = Int(members[members.count - 1])
                    // A time that doesn't read isn't restored (xar writes some it can't read back: FinderCreateTime's).
                    let time = XAR.time(Self.trimmed(raw))
                    if element == .mtime { catalog.records[record].modification = time } else { catalog.records[record].access = time }
                case .major, .minor:
                    let record = Int(members[members.count - 1])
                    guard let value = Self.decimal(Self.trimmed(raw)), value <= (element == .major ? 0xFF : 0xFF_FFFF) else {
                        catalog.records[record].problem = .invalidField
                        continue
                    }
                    let device = catalog.records[record].device ?? 0
                    catalog.records[record].device = element == .major ? device | value << 24 : device | value
                case .offset, .length, .size:
                    let value = Self.decimal(Self.trimmed(raw)).flatMap { Int(exactly: $0) }.flatMap { $0 <= Int.max / 4 ? $0 : nil }
                    if parent == .tocChecksum {
                        guard let value else { throw .invalidArchive("XAR TOC checksum's \(element == .offset ? "offset" : "size")") }
                        if element == .offset { tocChecksum?.offset = value } else { tocChecksum?.size = value }
                        continue
                    }
                    guard parent == .data || parent == .ea else { continue }
                    guard let value else {
                        catalog.records[Int(members[members.count - 1])].problem = .invalidField
                        continue
                    }
                    catalog.modifyData(parent == .data, members: members, attribute: attribute) { data in
                        switch element {
                        case .offset: data.offset = value
                        case .length: data.length = value
                        default: data.size = value
                        }
                    }
                case .archivedChecksum, .extractedChecksum:
                    let start = catalog.arena.count
                    let valid = Self.appendHex(Self.trimmed(raw), to: &catalog.arena)
                    try checkBudget(catalog)
                    let added = Int32(catalog.arena.count - start)
                    let archived = element == .archivedChecksum
                    catalog.modifyData(parent == .data, members: members, attribute: attribute) { data in
                        if archived { data.archived.digest.count += added } else { data.extracted.digest.count += added }
                    }
                    if !valid { catalog.records[Int(members[members.count - 1])].problem = .invalidChecksum }
                default: break
                }
            case .end:
                guard let element = elements.popLast() else { continue }
                switch element {
                case .file:
                    let record = Int(members.removeLast())
                    catalog.finishRecord(record)
                case .ea:
                    let owner = Int(catalog.attributes[Int(attribute)].owner)
                    let index = Int32(attribute)
                    if catalog.records[owner].attributes.isEmpty {
                        catalog.records[owner].attributes = index..<(index + 1)
                    } else {
                        catalog.records[owner].attributes = catalog.records[owner].attributes.lowerBound..<(index + 1)
                    }
                    attribute = -1
                default: break
                }
            }
        }
        guard sawTOC else { throw .invalidArchive("XAR TOC without a toc element") }
        if let tocChecksum {
            let styleName = tocChecksum.style.map { String(decoding: xml.extracting($0), as: UTF8.self) } ?? ""
            catalog.checksum = (XARDigest.Kind(styleName), styleName, tocChecksum.offset, tocChecksum.size)
        }
        if attributesInterleaved { catalog.regroupAttributes() }
        catalog.checkData(heapSize: heapSize)
        catalog.resolveHardLinks()
        return catalog
    }

    /// Changes the data of the open member (`<data>`) or of its open attribute (`<ea>`).
    private mutating func modifyData(_ isMember: Bool, members: [Int32], attribute: Int32, _ change: (inout XARDataRef) -> Void) {
        if isMember {
            let record = Int(members[members.count - 1])
            guard records[record].data != nil else { return }
            change(&records[record].data!)
        } else if attribute >= 0 {
            change(&attributes[Int(attribute)].data)
        }
    }

    /// A member's end: its name checked, its path's length from its folder's.
    private mutating func finishRecord(_ index: Int) {
        let record = records[index]
        let valid = Self.isValidName(arena.span.bytes.extracting(Int(record.name.start)..<Int(record.name.start + record.name.count)))
        let nameCount = Int(record.name.count)
        if !valid, record.problem == .none { records[index].problem = .invalidName }
        // Its path's length: saturating, past `PATH_MAX` it can't be made (nor can anything beneath it).
        let parentLength = record.parent >= 0 ? Int(records[Int(record.parent)].pathLength) : -1
        let length = min(parentLength + 1 + nameCount, Int(Int32.max))
        records[index].pathLength = Int32(length)
        if length > EntryPath.maximumByteCount, records[index].problem == .none { records[index].problem = .pathTooLong }
        // An original is a file: a hard link's original holds its data (none: empty, review 2026-12-12, H3).
        if record.kind == .hardLink, record.isOriginal { records[index].kind = .file }
    }

    /// Whether a member's name can be made: not empty, `.`, or `..`, and without `/` or NUL.
    private static func isValidName(_ name: RawSpan) -> Bool {
        let count = name.byteCount
        guard count > 0 else { return false }
        let first = name.byte(at: 0)
        if first == 0x2E, count == 1 || count == 2 && name.byte(at: 1) == 0x2E { return false }
        return name.firstByteOffset(where: { $0.matching(0x2F) | $0.matching(0) }) == nil
    }

    /// Attributes in their members' order (each member's together), when a member's came after a nested member's.
    private mutating func regroupAttributes() {
        // Counting sort by owner, keeping each member's order.
        var counts = [Int32](repeating: 0, count: records.count + 1)
        for attribute in attributes {
            counts[Int(attribute.owner) + 1] += 1
        }
        for index in 1..<counts.count {
            counts[index] += counts[index - 1]
        }
        var sorted = attributes
        var next = counts
        for attribute in attributes {
            sorted[Int(next[Int(attribute.owner)])] = attribute
            next[Int(attribute.owner)] += 1
        }
        attributes = sorted
        for index in records.indices {
            records[index].attributes = counts[index]..<counts[index + 1]
        }
    }

    /// Where the last member's data or attribute ends in the heap (at most half of `Int`'s range: an offset can be anything).
    var heapEnd: Int {
        var end = checksum.map { $0.offset.addingReportingOverflow($0.size).partialValue } ?? 0
        func add(_ data: XARDataRef) {
            guard data.offset >= 0, data.length >= 0 else { return }
            end = max(end, min(data.offset, Int.max / 4) + min(data.length, Int.max / 4))
        }
        for record in records { if let data = record.data { add(data) } }
        for attribute in attributes { add(attribute.data) }
        return end
    }

    /// Members whose data or attributes aren't within the heap fail.
    private mutating func checkData(heapSize: Int) {
        for index in records.indices {
            if let data = records[index].data, !Self.isWithinHeap(data, heapSize: heapSize) {
                records[index].problem = .outsideHeap
            }
            for attribute in records[index].attributes where !Self.isWithinHeap(attributes[Int(attribute)].data, heapSize: heapSize) {
                records[index].problem = .outsideHeap
            }
        }
    }

    /// Hard links to their originals: the originals' ids sorted once, each link's found by binary search (no
    /// dictionary). A link to no original, to an id two originals have, or to an original that isn't a file fails; the
    /// originals themselves are extracted (review 2026-12-12: duplicates failed the originals, and only when the archive
    /// had a link).
    private mutating func resolveHardLinks() {
        var originals: [(id: UInt64, record: Int32)] = []
        var hasLinks = false
        for index in records.indices {
            if records[index].isOriginal {
                originals.append((records[index].id, Int32(index)))
            } else if records[index].kind == .hardLink {
                hasLinks = true
            }
        }
        guard hasLinks else { return }
        originals.sort { $0.id < $1.id }
        for index in records.indices where records[index].kind == .hardLink && !records[index].isOriginal {
            let id = records[index].linkID
            var low = 0, high = originals.count
            while low < high {
                let middle = (low + high) / 2
                if originals[middle].id < id { low = middle + 1 } else { high = middle }
            }
            guard id > 0, low < originals.count, originals[low].id == id else {
                if records[index].problem == .none { records[index].problem = .missingOriginal }
                continue
            }
            let original = Int(originals[low].record)
            let problem: XARProblem = if low + 1 < originals.count, originals[low + 1].id == id {
                .duplicateID
            } else if records[original].kind != .file {
                .originalNotAFile
            } else {
                .none
            }
            guard problem == .none else {
                if records[index].problem == .none { records[index].problem = problem }
                continue
            }
            records[index].original = Int32(original)
            if !records[original].isReferenced {
                records[original].isReferenced = true
                records[original].ordinal = Int32(referencedOriginals)
                referencedOriginals += 1
            }
        }
    }

    // MARK: Fields

    /// `bytes` without leading and trailing XML whitespace.
    static func trimmed(_ bytes: RawSpan) -> RawSpan {
        var start = 0, end = bytes.byteCount
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }
        while start < end, isSpace(bytes.byte(at: start)) {
            start += 1
        }
        while end > start, isSpace(bytes.byte(at: end - 1)) {
            end -= 1
        }
        return bytes.extracting(start..<end)
    }

    /// A decimal number of at most 19 digits, nothing else.
    static func decimal(_ bytes: RawSpan) -> UInt64? {
        guard bytes.byteCount > 0, bytes.byteCount <= 19 else { return nil }
        var reader = AlignedBytesReader(bytes)
        do throws(BytesError) {
            let value = try reader.read(UInt64.self, asciiDigitsUpTo: 19)
            try reader.expectEnd()
            return value
        } catch {
            return nil
        }
    }

    /// An octal number of at most 11 digits (a mode), nothing else.
    static func octal(_ bytes: RawSpan) -> UInt64? {
        guard bytes.byteCount > 0, bytes.byteCount <= 11 else { return nil }
        var reader = AlignedBytesReader(bytes)
        return try? reader.read(UInt64.self, asciiOctalField: bytes.byteCount)
    }

    /// Appends the bytes of hexadecimal `text` (Bytes' decoder): `false` for an odd count, another character, or more
    /// than 64 bytes (no digest is longer), appending nothing.
    static func appendHex(_ text: RawSpan, to arena: inout [UInt8]) -> Bool {
        guard text.byteCount <= 128 else { return false }
        do throws(BytesError) {
            try arena.append(hexadecimal: text)
            return true
        } catch {
            return false
        }
    }

    /// A `<type>`'s kind.
    static func kind(_ text: RawSpan) -> XAREntryKind {
        func equals(_ name: StaticString) -> Bool { text.bytesEqual(name.bytes) }
        if equals("file") { return .file }
        if equals("directory") { return .directory }
        if equals("symlink") { return .symbolicLink }
        if equals("hardlink") { return .hardLink }
        if equals("fifo") { return .fifo }
        if equals("character special") { return .characterDevice }
        if equals("block special") { return .blockDevice }
        if equals("socket") { return .socket }
        return .other
    }

    /// A `<flags>` child's bit (the names `xar` writes), 0 for another.
    static func flag(_ name: RawSpan) -> UInt32 {
        func equals(_ literal: StaticString) -> Bool { name.bytesEqual(literal.bytes) }
        if equals("UserNoDump") { return 0x1 } // UF_NODUMP
        if equals("UserImmutable") { return 0x2 } // UF_IMMUTABLE
        if equals("UserAppend") { return 0x4 } // UF_APPEND
        if equals("UserOpaque") { return 0x8 } // UF_OPAQUE
        if equals("SystemArchived") { return 0x1_0000 } // SF_ARCHIVED
        if equals("SystemImmutable") { return 0x2_0000 } // SF_IMMUTABLE
        if equals("SystemAppend") { return 0x4_0000 } // SF_APPEND
        return 0
    }
}
