import Bytes
package import BytesCompression
public import Disk

/// A Microsoft cabinet (`.cab`), opened: its folders and files listed. Read with ``extract(into:options:)``,
/// ``verify(options:)``, and ``readContents(at:range:verifies:begin:piece:end:)``.
///
/// ```swift
/// let archive = try CabinetArchive(path: "/tmp/data1.cab")
/// for entry in archive.entries { print(entry.path, entry.size) }
/// let summary = try await archive.extract(into: destination)
/// ```
///
/// **Sets.** Data may be spread over several cabinets, each naming its neighbours. Opening any of them opens the whole
/// set, found beside it by those names; the entries are the set's. When one isn't there, can't be read, or isn't its neighbour's
/// neighbour (its set, its number, and the cabinet it names must all agree), the set ends before it: ``problems`` says so, the entries
/// with data in it fail, and the others are read. Nothing is ever joined over a gap.
///
/// **Programs.** A Windows program with a cabinet in it is read as the cabinet: IExpress's packages (a resource named `CABINET`)
/// and programs with one appended.
///
/// Opening reads headers only, in the mapped files. Copies share the mappings, which go with the last of them.
public struct CabinetArchive: Sendable {
    /// The path given to open it.
    public let path: FilePath
    /// The size of the cabinet opened, and what its header says it is, with the signature that may follow it: more for one cut
    /// short.
    public let byteCount: Int
    public let statedByteCount: Int
    let storage: CabinetStorage

    /// Whether `bytes` start with a cabinet's signature.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        bytes.hasPrefix(Byte4(ascii: "MSCF"))
    }

    /// Where the cabinet in the Windows program `bytes` is, or `nil` if they aren't one with a cabinet in it.
    package static func embeddedRange(in bytes: RawSpan) -> Range<Int>? {
        guard let program = PortableExecutable(bytes) else { return nil }
        if let resource = program.rawDataResource(named: "CABINET"), hasMagic(bytes.extracting(resource)) { return resource }
        if let overlay = program.overlayStart, hasMagic(bytes.extracting(overlay...)) { return overlay..<bytes.byteCount }
        return nil
    }

    /// Whether the file `bytes` is a Windows program with a cabinet in it.
    public static func isSelfExtractor(_ bytes: RawSpan) -> Bool {
        embeddedRange(in: bytes) != nil
    }

    /// Opens the cabinet at `path`, and the rest of its set.
    ///
    /// - Throws: ``CabinetError/disk(_:)`` if the file can't be opened; ``CabinetError/notACabinet``;
    ///   ``CabinetError/unsupportedVersion(major:minor:)``; ``CabinetError/truncated(_:)`` and
    ///   ``CabinetError/invalidHeader(_:)`` for damage to this cabinet's headers. (What's wrong with another of the set is one of
    ///   its ``problems``.)
    public init(path: FilePath) throws(CabinetError) {
        try self.init(opening: Cabinet(path: path))
    }

    /// ``init(path:)`` for a cabinet the caller mapped (a split one's parts, joined), named `path`: the others of its set are
    /// looked for beside that.
    public init(file: MappedFile, path: FilePath) throws(CabinetError) {
        try self.init(opening: Cabinet(file: file, path: path))
    }

    private init(opening cabinet: Cabinet) throws(CabinetError) {
        path = cabinet.path
        byteCount = cabinet.range.count
        statedByteCount = cabinet.header.cabinetSize + cabinet.signatureSize
        storage = try CabinetStorage(opening: cabinet)
    }

    /// Every file, in the set's order.
    public var entries: CabinetEntries { CabinetEntries(storage: storage) }

    /// How many cabinets of the set were opened.
    public var cabinetCount: Int { storage.cabinets.count }

    /// How many folders (runs of files compressed together) the set has.
    public var folderCount: Int { storage.folders.count }

    /// What's wrong with the set beyond its files: a cabinet that is missing, damaged, or not the neighbour it's named as, whether or not a
    /// file reaches into it, and cabinets that contradict each other. ``extract(into:options:)`` and ``verify(options:)`` report these too.
    public var problems: [CabinetError] { storage.problems }

    /// How each folder is compressed (`nil` for a method cabinets don't define).
    package var methods: [CabinetMethod?] {
        storage.folders.map { try? CabinetMethod(typeCompress: $0.typeCompress) }
    }

    /// Nothing to close: the mappings go with the last copy. (For the archive layer, which closes every format's reader.)
    public func close() {}
}

/// One opened cabinet of a set.
struct Cabinet: Sendable {
    let file: MappedFile
    let path: FilePath
    /// Where the cabinet is in its file (all of it, but for a program's).
    let range: Range<Int>
    let header: CabinetHeader
    let reserves: (folder: Int, data: Int)
    /// Its neighbours' file names, if it says it has them.
    let previous: String?
    let next: String?
    /// Where its folders' records start.
    let foldersOffset: Int

    /// Its directory, checked (set once the rest is).
    private(set) var directory: CabinetDirectory?

    /// The size of the Authenticode signature after the cabinet, which 20 reserved bytes of its header place: 0 without one.
    var signatureSize: Int {
        guard header.flags & CabinetHeader.hasReserves != 0, let sizes = try? bytes.read(ReservedSizes.self, at: CabinetHeader.byteCount), sizes.header >= 20,
              let place = try? bytes.read(SignaturePlace.self, at: CabinetHeader.byteCount + ReservedSizes.byteCount), place.offset == header.cabinetSize
        else { return 0 }
        return place.size
    }

    /// Its file's name.
    var name: String { path.lastComponent?.string ?? path.string }
    var bytes: RawSpan { file.bytes.extracting(range) }

    /// Maps the file at `path`, reads its header, and checks its directory.
    init(path: FilePath) throws(CabinetError) {
        try self.init(file: rethrowing(as: { CabinetError($0) }) { () throws(DiskError) in try MappedFile(path: path) }, path: path)
    }

    init(file: MappedFile, path: FilePath) throws(CabinetError) {
        var range = 0..<file.count
        if !CabinetArchive.hasMagic(file.bytes) {
            guard let embedded = CabinetArchive.embeddedRange(in: file.bytes) else { throw .notACabinet }
            range = embedded
        }
        self.file = file
        self.path = path
        self.range = range
        let bytes = file.bytes.extracting(range)
        guard let header = try? bytes.read(CabinetHeader.self, at: 0) else { throw .truncated("the header") }
        self.header = header
        guard header.majorVersion == 1 else { throw .unsupportedVersion(major: header.majorVersion, minor: header.minorVersion) }
        var at = CabinetHeader.byteCount, folderReserve = 0, dataReserve = 0
        if header.flags & CabinetHeader.hasReserves != 0 {
            guard let sizes = try? bytes.read(ReservedSizes.self, at: at) else { throw .truncated("the header") }
            (folderReserve, dataReserve) = (sizes.folder, sizes.data)
            at += ReservedSizes.byteCount + sizes.header
        }
        reserves = (folderReserve, dataReserve)
        // A cabinet's name, then its disk's (a label, not needed).
        func names() throws(CabinetError) -> String {
            var name = ""
            for part in 0..<2 {
                guard at <= bytes.byteCount, let end = bytes.extracting(at...).firstByteOffset(where: { $0.matching(0) }) else { throw .truncated("the header") }
                if part == 0 { name = String(decoding: [UInt8](copying: bytes.extracting(at..<(at + end))), as: UTF8.self) }
                at += end + 1
            }
            return name
        }
        previous = header.flags & CabinetHeader.hasPrevious != 0 ? try names() : nil
        next = header.flags & CabinetHeader.hasNext != 0 ? try names() : nil
        foldersOffset = at
        directory = try CabinetDirectory(self)
    }
}
