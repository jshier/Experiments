import Bytes
public import BytesAsync
import BytesCompression
import BytesCrypto
public import Disk

/// A XAR archive (`xar`'s, bsdtar's), opened: mapped, its table of contents decoded, checked against its checksum, and
/// read into a catalog. Read with ``entries``, ``contents(of:)``, ``verify()``, and ``extract(into:options:)``.
///
/// ```swift
/// let archive = try XARArchive(path: FilePath("/tmp/tree.xar"))
/// for entry in archive.entries { print(entry.path, entry.size) }
/// let failures = try await archive.verify()
/// ```
///
/// Members' data is stored as is or compressed with gzip (zlib, as `xar` writes it), bzip2, LZMA (`xz`'s container, or
/// bsdtar's LZMA_Alone), or xz; others fail when read, with ``XARError/unsupportedEncoding(_:_:)``. Their archived
/// checksums (of the stored bytes) and extracted checksums (of the decoded ones) are checked in SHA-1, SHA-256,
/// SHA-512, or MD5; checksums in other styles aren't checked. Signatures (a package's) aren't checked: a `.xip` is
/// ``XIPArchive``'s.
public struct XARArchive: Sendable {
    /// The archive's path.
    public let path: FilePath
    let file: MappedFile
    /// Where the heap starts: past the header and the compressed TOC. Members' offsets are the heap's.
    let heapStart: Int
    var catalog: XARCatalog
    /// The TOC's limit: also the most bytes of failures listed (paths deep in a small TOC add up).
    let maximumByteCount: Int

    /// The TOC's largest decoded size by default: 256 MiB.
    public static let defaultMaximumTOCSize = 256 << 20
    /// The largest `maximumTOCSize` taken: 1 GiB (the catalog's offsets are 32-bit).
    public static let maximumTOCSizeLimit = 1 << 30

    /// Whether `bytes` start with `xar!`.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        XAR.hasMagic(bytes)
    }

    /// Opens the archive at `path`: maps it, decodes its TOC, checks the TOC's checksum, and reads its members.
    ///
    /// - Parameters:
    ///   - path: The archive.
    ///   - maximumTOCSize: The TOC's largest decoded size, the most memory its catalog may take (a TOC of empty
    ///     members compresses ~1000:1), and the most bytes of failures listed; at most ``maximumTOCSizeLimit``.
    /// - Throws: ``XARError/disk(_:)`` if it can't be opened; ``XARError/notAXARArchive``,
    ///   ``XARError/unsupportedVersion(_:)``, ``XARError/truncated(_:)``, ``XARError/invalidArchive(_:)`` for a damaged
    ///   header or TOC; ``XARError/checksumMismatch(_:_:)`` for the TOC's; ``XARError/unsupported(_:)`` for a TOC
    ///   checksum in a style this can't compute; ``XARError/limitExceeded(_:)`` past `maximumTOCSize`.
    public init(path: FilePath, maximumTOCSize: Int = defaultMaximumTOCSize) throws(XARError) {
        let file = try rethrowing(as: { XARError.disk($0) }) { () throws(DiskError) in try MappedFile(path: path) }
        try self.init(file: file, path: path, maximumTOCSize: maximumTOCSize)
    }

    /// The archive in `file`, mapped by the caller.
    public init(file: MappedFile, path: FilePath, maximumTOCSize: Int = defaultMaximumTOCSize) throws(XARError) {
        self.file = file
        self.path = path
        let maximumTOCSize = min(maximumTOCSize, Self.maximumTOCSizeLimit)
        maximumByteCount = maximumTOCSize
        let bytes = file.bytes
        let header: XARHeaderRecord
        do throws(XAR.HeaderProblem) {
            // The TOC's decoded size may be past the limit: refused as `limitExceeded`, below.
            header = try XAR.header(bytes, fileSize: bytes.byteCount, maximumTOCSize: Int.max)
        } catch {
            switch error {
            case .tooShort: throw XAR.hasMagic(bytes) ? .truncated("the header") : .notAXARArchive
            case .magic: throw .notAXARArchive
            case let .version(version, headerSize):
                throw version == 1 ? .invalidArchive("header (\(headerSize) bytes)") : .unsupportedVersion(version)
            case let .tocSizes(compressed, decoded):
                throw compressed > bytes.byteCount ? .truncated("the table of contents") : .invalidArchive("table of contents' sizes \(compressed)/\(decoded)")
            }
        }
        guard header.tocSize <= maximumTOCSize else { throw .limitExceeded("table of contents") }
        // Deflate expands at most ~1,032:1: a larger claim is false, and would size the TOC's buffer.
        guard header.tocSize <= header.tocCompressedSize &* 1_032 &+ 1_024 else {
            throw .invalidArchive("table of contents' sizes \(header.tocCompressedSize)/\(header.tocSize)")
        }
        heapStart = header.headerSize + header.tocCompressedSize
        let compressed = bytes.extracting(header.headerSize..<heapStart)
        let xml = try rethrowing(as: { XARError.invalidArchive("table of contents (\($0))") }) { () throws(BytesError) in
            try XAR.tableOfContents(compressed, size: header.tocSize)
        }
        let heapSize = bytes.byteCount - heapStart
        catalog = try XARCatalog.parse(xml.span.bytes, heapSize: heapSize, maximumByteCount: maximumTOCSize)
        try Self.checkTableOfContents(compressed, algorithm: Int(header.checksumAlgorithm), catalog: catalog, heap: bytes.extracting(heapStart...))
    }

    /// Where the archive ends, by its table of contents: after the last member's data or attribute. Past the file's end when
    /// the file is cut short.
    public var end: Int { heapStart.addingReportingOverflow(catalog.heapEnd).partialValue }

    /// The TOC's checksum, as bsdtar checks it: none when the header says none (0); otherwise the TOC's checksum
    /// element names its style and place in the heap, over the compressed TOC.
    static func checkTableOfContents(_ compressed: RawSpan, algorithm: Int, catalog: XARCatalog, heap: RawSpan) throws(XARError) {
        guard algorithm != 0 else { return }
        guard let checksum = catalog.checksum else { throw .invalidArchive("table of contents (no checksum)") }
        guard let kind = checksum.kind else { throw .unsupported("table of contents checksum \(checksum.styleName)") }
        guard checksum.size == kind.digestByteCount, checksum.offset <= heap.byteCount - checksum.size else {
            throw checksum.offset > heap.byteCount ? .truncated("the table of contents' checksum") : .invalidArchive("table of contents' checksum")
        }
        let digest = kind.hash(compressed)
        guard constantTimeEquals(digest.bytes, heap.extracting(checksum.offset..<(checksum.offset + checksum.size))) else {
            throw .checksumMismatch("", .tableOfContents)
        }
    }

    /// Ends this copy's use of the archive. (The mapping goes with the last copy.)
    public func close() {}

    /// Every member, in the TOC's order (a folder before what's in it). Each holds its whole path: for a large archive,
    /// ``forEachEntry(_:)`` makes one at a time.
    public var entries: [XAREntry] {
        var entries: [XAREntry] = []
        entries.reserveCapacity(catalog.records.count)
        forEachEntry { entries.append($0) }
        return entries
    }

    /// Calls `body` with each member, in the TOC's order, its path made as it's reached (one buffer for every path).
    ///
    /// - Throws: What `body` throws.
    public func forEachEntry<E: Error>(_ body: (XAREntry) throws(E) -> Void) throws(E) {
        var walker = XARPathWalker()
        for index in catalog.records.indices {
            walker.move(to: index, in: catalog)
            try body(XAREntry(catalog: catalog, index: index, path: String(decoding: walker.path, as: UTF8.self)))
        }
    }

    /// Calls `body` with each member's path, in the TOC's order: ``forEachEntry(_:)`` without making entries or strings.
    public func forEachPath(_ body: (RawSpan) -> Void) {
        var walker = XARPathWalker()
        for index in catalog.records.indices {
            walker.move(to: index, in: catalog)
            body(walker.path.span.bytes)
        }
    }

    /// How many members have checksums, all in styles this doesn't compute, so nothing checked but their sizes and what their compression
    /// checks; and the first such style.
    public var uncheckedMembers: (count: Int, style: String) {
        let catalog = catalog
        var count = 0, style = ""
        for record in catalog.records {
            guard let data = record.data, data.archived.kind == nil, data.extracted.kind == nil, let unknown = [data.archived, data.extracted].first(where: { $0.unknownStyle.count > 0 }) else { continue }
            if count == 0 { style = String(decoding: catalog.text(unknown.unknownStyle), as: UTF8.self) }
            count += 1
        }
        return (count, style)
    }

    /// A member's decoded data (a hard link's original's), checked against its checksums and size.
    ///
    /// - Throws: ``XARError/invalidArchive(_:)`` for a member that fails on its own (its name, its fields, a hard link
    ///   without its original); ``XARError/unsupportedEncoding(_:_:)``, ``XARError/decoding(_:_:)``,
    ///   ``XARError/checksumMismatch(_:_:)``, ``XARError/sizeMismatch(_:)``.
    public func contents(of entry: XAREntry) throws(XARError) -> [UInt8] {
        try rethrowing(as: { $0.named(entry.path) }) { () throws(XARError) in try catalog.check(entry.index) }
        let record = catalog.records[entry.index]
        let holder = record.kind == .hardLink && record.original >= 0 ? catalog.records[Int(record.original)] : record
        guard let data = holder.data else { return [] }
        var reader = XARMemberReader()
        var bytes: [UInt8] = []
        // The TOC's size, believed up to 16 MiB: past it the array grows as the member decodes.
        bytes.reserveCapacity(min(data.size, 1 << 24))
        try rethrowing(as: { $0.named(entry.path) }) { () throws(XARError) in
            try reader.decode(data, in: self) { (piece: RawSpan) throws(XARError) in bytes.append(copying: piece) }
        }
        return bytes
    }

    /// Decodes every member's data and extended attributes and checks their checksums and sizes, on every core by default,
    /// largest members first.
    ///
    /// - Parameters:
    ///   - workers: The most members to decode at once, and the most tasks for one large member.
    ///   - resources: The machine that large members are shared out on.
    /// - Returns: The members that failed, in the TOC's order: their own problems (names, fields, attributes' names, hard
    ///   links' originals) and their data's. Members beneath one that failed aren't listed, as extraction doesn't make
    ///   them.
    /// - Throws: ``XARError/cancelled`` if cancelled before every member was checked; ``XARError/limitExceeded(_:)``
    ///   when the failures' paths pass the TOC's limit.
    public func verify(workers: Int = SystemResources.current.cores, resources: SystemResources = .current) async throws(XARError) -> [XARFailure] {
        try await verify(workers: workers, on: resources, onSplit: nil)
    }

    /// ``verify(workers:resources:)``, watched.
    ///
    /// - Parameter onSplit: As ``XARExtractionOptions/onSplit``.
    package func verify(workers: Int, on system: SystemResources, onSplit: (@Sendable (Int) -> Void)?) async throws(XARError) -> [XARFailure] {
        var work = XARLanes.Work()
        for record in catalog.records { if let data = record.data { work.add(data) } }
        let lanes = XARLanes(work, on: system, atMost: workers, onSplit: onSplit)
        guard let failed = await checkEach(MemberChecks(archive: self, lanes: lanes), workers: workers) else { throw .cancelled }
        guard !failed.isEmpty else { return [] }
        var failures = XARFailureList(budget: maximumByteCount)
        var walker = XARPathWalker()
        // Failed, or beneath one that did (a parent comes before its members).
        var isOut = [Bool](repeating: false, count: catalog.records.count)
        var next = 0
        for index in catalog.records.indices {
            let parent = Int(catalog.records[index].parent)
            let isBeneathFailure = parent >= 0 && isOut[parent]
            isOut[index] = isBeneathFailure
            guard next < failed.count, failed[next].item == index else { continue }
            if !isBeneathFailure {
                isOut[index] = true
                walker.move(to: index, in: catalog)
                try failures.append(index: index, path: walker.path, failed[next].error)
            }
            next += 1
        }
        return failures.sorted()
    }
}

/// The members as `checkEach` checks them: what the TOC says of each, then its attributes and data decoded.
private struct MemberChecks: ItemChecker {
    let archive: XARArchive
    /// What's left to decode, if there's a large member.
    let lanes: XARLanes?

    var itemCount: Int { archive.catalog.records.count }

    func size(of item: Int) -> UInt64? {
        let record = archive.catalog.records[item]
        var bytes = UInt64(clamping: record.data?.size ?? 0)
        for attribute in record.attributes {
            bytes = bytes.addingSaturating(UInt64(clamping: archive.catalog.attributes[Int(attribute)].data.size))
        }
        return bytes
    }

    func makeState() -> XARMemberReader { XARMemberReader(readsWhole: true) }

    // (Both ways are functions of their own: with what they have in its frame, this one takes each worker's task a malloc.)
    nonisolated(nonsending) func check(_ item: Int, with reader: inout XARMemberReader) async -> ItemCheck<XARError> {
        lanes == nil ? checkAlone(item, with: &reader) : await checkInLanes(item, with: &reader)
    }

    @inline(never)
    private func checkAlone(_ item: Int, with reader: inout XARMemberReader) -> ItemCheck<XARError> {
        do throws(XARError) {
            if let data = try checkAttributes(item, with: &reader) { try reader.decode(data, in: archive, Self.drop) }
            return .intact
        } catch {
            return error == .cancelled ? .stopped : .failed(error)
        }
    }

    @inline(never)
    private nonisolated(nonsending) func checkInLanes(_ item: Int, with reader: inout XARMemberReader) async -> ItemCheck<XARError> {
        do throws(XARError) {
            guard let data = try checkAttributes(item, with: &reader) else { return .intact }
            if try await lanes!.decode(data, in: archive, with: &reader, into: .memory, { bytes throws(XARError) in try Self.drop(bytes) }) { return .intact }
            try reader.decode(data, in: archive, Self.drop)
            return .intact
        } catch {
            return error == .cancelled ? .stopped : .failed(error)
        }
    }

    /// Everything but a member's data, which it returns.
    private func checkAttributes(_ item: Int, with reader: inout XARMemberReader) throws(XARError) -> XARDataRef? {
        // (The catalog where it is: a copy retains what every worker shares.)
        let record = archive.catalog.records[item]
        try archive.catalog.check(item)
        for attribute in record.attributes {
            try reader.decode(archive.catalog.attributes[Int(attribute)].data, in: archive, Self.drop)
        }
        return record.data
    }

    /// A piece decoded: nothing to do with it but see whether to go on.
    static func drop(_: RawSpan) throws(XARError) {
        if Task.isCancelled { throw .cancelled }
    }
}

/// A member of a XAR archive, for listing.
public struct XAREntry: Sendable {
    /// Its place in the TOC.
    public let index: Int
    /// Its path (names joined with `/`, as UTF-8).
    public let path: String
    public let kind: XAREntryKind
    /// Its data's decoded size (0 without data).
    public let size: Int
    /// A symbolic link's target.
    public let linkTarget: String?
    /// Its modification time, in seconds since 1970.
    public let modificationTime: Int64?
    /// Its permissions, with any setuid, setgid, and sticky bits.
    public let mode: UInt16?

    init(catalog: XARCatalog, index: Int, path: String) {
        let record = catalog.records[index]
        self.index = index
        self.path = path
        kind = record.kind
        size = record.data?.size ?? 0
        linkTarget = record.kind == .symbolicLink ? String(decoding: catalog.text(record.target), as: UTF8.self) : nil
        modificationTime = record.modification
        mode = record.mode
    }
}

/// A member that failed, and why.
public struct XARFailure: Error, Sendable, CustomStringConvertible {
    /// Its place in the TOC.
    public let index: Int
    /// Its path.
    public let path: String
    public let error: XARError

    public var description: String { "\(path): \(error)" }
}

extension XARProblem {
    /// The member's own problem as its error (the caller names the member).
    func check() throws(XARError) {
        switch self {
        case .none: return
        case .invalidName: throw .invalidArchive("name")
        case .pathTooLong: throw .invalidArchive("path (longer than PATH_MAX)")
        case .missingOriginal: throw .invalidArchive("hard link (no original with its id)")
        case .duplicateID: throw .invalidArchive("hard link (two originals have its id)")
        case .originalNotAFile: throw .invalidArchive("hard link (its original isn't a file)")
        case .outsideHeap: throw .truncated("")
        case .invalidChecksum: throw .invalidArchive("checksum")
        case .invalidField: throw .invalidArchive("field")
        }
    }
}

/// Failures as they're found, their paths' bytes held to a budget (a small TOC can nest thousands of failing members
/// deep: review 2026-12-12).
struct XARFailureList {
    private var failures: [XARFailure] = []
    private var byteCount = 0
    let budget: Int

    init(budget: Int) {
        self.budget = budget
    }

    /// Adds the member at `index`, its path's `bytes`, and its error, named.
    ///
    /// - Throws: ``XARError/limitExceeded(_:)`` past the budget.
    mutating func append(index: Int, path bytes: [UInt8], _ error: XARError) throws(XARError) {
        try append(index: index, path: String(decoding: bytes, as: UTF8.self), error)
    }

    mutating func append(index: Int, path: String, _ error: XARError) throws(XARError) {
        byteCount &+= path.utf8.count &+ 64
        guard byteCount <= budget else { throw .limitExceeded("list of failures") }
        failures.append(XARFailure(index: index, path: path, error: error.named(path)))
    }

    /// The failures in the TOC's order (Disk reports its own as writers finish).
    func sorted() -> [XARFailure] {
        failures.sorted { $0.index < $1.index }
    }
}

/// Members' paths as bytes, one buffer for every member: the TOC nests members, so in its order each one's parent is
/// open; a member out of order (a hard link, planned last) has its folders' chain opened from the top.
struct XARPathWalker {
    private(set) var path: [UInt8] = []
    /// The open members, outermost first: each one's record and the length of its path.
    private var open: [(record: Int32, end: Int)] = []

    mutating func move(to index: Int, in catalog: XARCatalog) {
        let record = catalog.records[index]
        while let last = open.last, last.record != record.parent {
            open.removeLast()
        }
        if record.parent >= 0, open.isEmpty {
            path.removeAll(keepingCapacity: true)
            var chain: [Int32] = []
            var parent = record.parent
            while parent >= 0 {
                chain.append(parent)
                parent = catalog.records[Int(parent)].parent
            }
            for folder in chain.reversed() {
                if !open.isEmpty { path.append(0x2F) }
                path.append(copying: catalog.text(catalog.records[Int(folder)].name))
                open.append((folder, path.count))
            }
        }
        path.removeSubrange((open.last?.end ?? 0)...)
        if !open.isEmpty { path.append(0x2F) }
        path.append(copying: catalog.text(record.name))
        open.append((Int32(index), path.count))
    }
}

/// Decodes members' data: one decompressor and a 1 MiB buffer, reused (a writer's, or a verification's).
@safe struct XARMemberReader: ~Copyable {
    /// Each piece handed on: 1 MiB, as Disk's writers stage.
    static let pieceSize = 1 << 20

    var decompressor = Decompressor()
    let buffer: UnsafeMutableRawBufferPointer

    /// Keeps a member's stored bytes asked for ahead of the decoder.
    var readAhead: MappedFile.ReadAhead

    /// - Parameter readsWhole: This reader and those beside it read every member between them (small ones are read ahead too).
    init(readsWhole: Bool = false) {
        readAhead = MappedFile.ReadAhead(readsWhole: readsWhole)
        // Unsafe: the buffer's memory. Safe: freed once, in `deinit`; used only through spans within `decode`.
        unsafe buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.pieceSize, alignment: 16)
    }

    deinit {
        // Unsafe: frees the buffer. Safe: allocated here; no span over it outlives a `decode` call.
        unsafe buffer.deallocate()
    }

    /// The decoded bytes of small members that the shares haven't been told of.
    var begun: UInt64 = 0

    /// The format of data in `encoding` whose stored bytes are `input`: gzip's magic or zlib, xz's magic or
    /// LZMA_Alone (its 13-byte header: the bytes past it), `nil` for data stored as is.
    static func format(_ data: XARDataRef, _ input: RawSpan, in catalog: XARCatalog) throws(XARError) -> (DecompressionFormat, skip: Int)? {
        func starts(with magic: [UInt8]) -> Bool {
            input.byteCount >= magic.count && input.extracting(first: magic.count).bytesEqual(magic.span.bytes)
        }
        switch data.encoding {
        case .none: return nil
        case .gzip: return (.deflate(starts(with: [0x1F, 0x8B]) ? .gzip : .zlib), 0)
        case .bzip2: return (.bzip2, 0)
        case .xz: return (.xz(sizeHint: data.size), 0)
        case .lzma:
            if starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return (.xz(sizeHint: data.size), 0) }
            // A short header is `insufficientData`, an invalid properties byte `invalidValue`.
            let (properties, decodedSize) = try rethrowing(as: { XARError.decoding($0, "") }) { () throws(BytesError) in
                try LZMAProperties.alone(input)
            }
            return (.lzma(properties, uncompressedSize: decodedSize.flatMap { Int(exactly: $0) }), LZMAProperties.aloneHeaderSize)
        case .unknown:
            throw .unsupportedEncoding(String(decoding: catalog.text(data.encodingName), as: UTF8.self), "")
        }
    }

    /// Decodes `data` from the archive's heap, handing `body` each piece in order, then checks its size and checksums.
    /// Errors name no member (the caller names one).
    ///
    /// - Throws: ``XARError/unsupportedEncoding(_:_:)``, ``XARError/truncated(_:)`` for data past the heap,
    ///   ``XARError/decoding(_:_:)``, ``XARError/checksumMismatch(_:_:)`` (archived first, before anything is
    ///   decoded), ``XARError/sizeMismatch(_:)``; what `body` throws.
    mutating func decode(_ data: XARDataRef, in archive: borrowing XARArchive, _ body: (RawSpan) throws(XARError) -> Void) throws(XARError) {
        var stepper = XARStepper(data: data)
        // Unsafe: a piece in the buffer or the mapping. Safe: handed on before the next step reuses the buffer.
        while let piece = try unsafe stepper.next(with: &self, in: archive) {
            try body(unsafe RawSpan(_unsafeBytes: piece))
        }
    }
}
