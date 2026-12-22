import Bytes
public import BytesCompression
import BytesCompressionAsync
public import Disk

/// A Debian package (`.deb`, `.udeb`; deb(5)): an `ar` archive of `debian-binary`, `control.tar[.gz|.xz|.zst]`, and
/// `data.tar[.gz|.xz|.zst|.bz2|.lzma]`, extracted as `dpkg-deb -R` extracts it: the data archive's tree, and the control
/// archive's files in `DEBIAN/`. Members whose names start with `_` are ignored.
///
/// Both archives are ``StreamArchive`` ranges of the one file, walked into one extraction, listing, or read: the control
/// archive's entries first (its root the entry `DEBIAN`), then the data's. A data entry in `DEBIAN` fails an extraction,
/// as it fails `dpkg-deb`.
public final class DebianPackage: Sendable {
    public let path: FilePath
    /// The file's size.
    public let size: Int
    private let file: InputFile
    let control: StreamArchive
    let data: StreamArchive

    /// The bytes per block the control archive (a few KB) is read in or decoded into.
    private static let controlBlockSize = 128 << 10

    /// Opens `path`: the package's member headers are read (a read each), and each archive's first bytes.
    ///
    /// - Throws: ``AEAError/invalidArchive(_:)`` for another format or members out of order, ``AEAError/truncated``,
    ///   ``AEAError/unsupportedArchive(_:)`` for another major format version or compression.
    public convenience init(path: FilePath) throws(AEAError) {
        try self.init(file: AEAArchive.open(path), path: path)
    }

    /// ``init(path:)`` for a package the caller opened (a split one's parts, `InputFile(parts:)`), named `path`. The package's
    /// to close from here on, also when this throws.
    public init(file: InputFile, path: FilePath) throws(AEAError) {
        // Closed by `close()`, or here if `init` throws.
        do throws(AEAError) {
            var members = try Ar.members(of: file) { $0.name.starts(with: "data.tar".utf8) }
            guard members.first?.name == Array("debian-binary".utf8) else { throw .invalidArchive("not a Debian package") }
            let version = try AEAArchive.read(file, at: members[0].data.lowerBound, count: min(members[0].data.count, 2))
            guard version == Array("2.".utf8) else { throw .unsupportedArchive("a Debian package format other than 2") }
            members.removeFirst()
            members.removeAll { $0.name.first == UInt8(ascii: "_") }
            guard members.count >= 2 else { throw .invalidArchive("a Debian package without its control and data archives") }
            control = try Self.part(members[0], "control.tar", ["gz", "xz", "zst"], file, path, blockSize: Self.controlBlockSize)
            data = try Self.part(members[1], "data.tar", ["gz", "xz", "zst", "bz2", "lzma"], file, path, blockSize: StreamArchive.defaultBlockSize)
        } catch {
            file.close()
            throw error
        }
        self.file = file
        self.path = path
        size = file.count
    }

    /// The archive in `member`, named `name` with one of `extensions` or none.
    private static func part(
        _ member: Ar.Member, _ name: String, _ extensions: [String], _ file: InputFile, _ path: FilePath, blockSize: Int
    ) throws(AEAError) -> StreamArchive {
        let text = String(decoding: member.name, as: UTF8.self)
        guard text == name || text.hasPrefix(name + ".") else { throw .invalidArchive("a Debian package member \(text) where \(name) goes") }
        let ext = text == name ? nil : String(text.dropFirst(name.count + 1))
        guard ext.map(extensions.contains) ?? true else { throw .unsupportedArchive("a package member compressed as \(text)") }
        return try StreamArchive(part: file, path: path, range: member.data, kind: .tar, extension: ext, blockSize: blockSize)
    }

    /// The data archive's compression; `nil` for none.
    public var compression: DecompressionFormat? { data.compression }

    /// Closes the file: the end of reading it. Safe to call more than once.
    public func close() {
        file.close()
    }

    private func package(_ options: AEAReadOptions, heldBeyondDecoding held: Int) -> PackageWalk {
        PackageWalk(control: control.source(options, heldBeyondDecoding: held))
    }

    /// Extracts the package into `destination`, a directory the caller opened, as ``StreamArchive``'s
    /// `extract(into:options:)` does: the data archive's tree, and the control files in `DEBIAN/`.
    ///
    /// - Throws: ``AEAError/reservedPath(_:)`` for data with an entry in `DEBIAN`.
    @concurrent @discardableResult
    public func extract(into destination: Destination, options: AEAExtractionOptions = .init()) async throws(AEAError) -> AEAStatistics {
        let target = try Extractor.reopen(destination, options: options)
        var walk = package(options.read, heldBeyondDecoding: options.heldBuffers)
        walk.foldsCase = !target.isCaseSensitive
        // A selected hard link may name a file the filter refused in either archive.
        if options.filter != nil { walk.lateControl = control.source(options.read, heldBeyondDecoding: options.heldBuffers) }
        return try await Extractor.extract(
            data.source(options.read, heldBeyondDecoding: options.heldBuffers), format: .tar, into: target, options: options,
            expectedBytes: 3 * data.range.count, reader: data, package: walk
        )
    }

    /// Decodes both archives and calls `body` with each entry, in order.
    @concurrent @discardableResult
    public func forEachEntry(options: AEAReadOptions = .init(), _ body: @escaping (AAEntry) -> Void) async throws(AEAError) -> AEAStatistics {
        try await Lister.list(
            data.source(options, heldBeyondDecoding: 0), format: .tar, package: package(options, heldBeyondDecoding: 0), body
        )
    }

    /// Decodes both archives and parses every entry, making nothing: whether the package is intact (the compressions'
    /// checks, tar's header checksums) and can be extracted as far as its names say: data in `DEBIAN` fails
    /// (``AEAError/reservedPath(_:)``; another case of the name only on extraction, onto a volume that folds it).
    @concurrent @discardableResult
    public func verify(options: AEAReadOptions = .init()) async throws(AEAError) -> AEAStatistics {
        try await Lister.list(
            data.source(options, heldBeyondDecoding: 0), format: .tar, package: package(options, heldBeyondDecoding: 0),
            reservesControl: true, nil
        )
    }

    /// Walks the package's entries into the bodies, as ``StreamArchive``'s
    /// `readContents(options:selecting:range:verifies:begin:piece:end:)` does.
    public func readContents(
        options: AEAReadOptions = .init(),
        selecting decide: (_ entry: StreamEntryHeader, _ names: RawSpan) -> EntryDecision,
        range: Range<Int>? = nil, verifies: Bool = true,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await readContents(options: options, counter: nil, selecting: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end)
    }

    package func readContents(
        options: AEAReadOptions, counter: ContentReadCounter?,
        selecting decide: (StreamEntryHeader, RawSpan) -> EntryDecision,
        range: Range<Int>?, verifies: Bool,
        begin: (StreamEntryHeader) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryHeader, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        try await ContentWalk.read(
            data.source(options, heldBeyondDecoding: 0), format: .tar, assurance: .none, counter: counter,
            decide: decide, range: range, verifies: verifies, begin: begin, piece: piece, end: end,
            package: package(options, heldBeyondDecoding: 0)
        )
    }

    /// Reads the entries at `locations` (recorded by a walk of this package), as ``StreamArchive``'s
    /// `readContents(at:options:range:verifies:begin:piece:end:)` does: the control archive's, then the data's.
    public func readContents(
        at locations: some Collection<StreamEntryLocation>, options: AEAReadOptions = .init(), range: Range<Int>? = nil,
        verifies: Bool = true,
        begin: (StreamEntryLocation) -> ContentFlow,
        piece: (RawSpan) -> ContentFlow,
        end: (StreamEntryLocation, ContentCheck<AEAError>) -> ContentFlow
    ) async throws(AEAError) -> Bool {
        // The data part's locations carry its mark: taken off for its walk, and put back for the bodies.
        let bit = PackageWalk.partBit
        var controls: [StreamEntryLocation] = [], datas: [StreamEntryLocation] = []
        for var location in locations {
            if location.headerOffset >= 0, location.headerOffset & bit != 0 {
                location.headerOffset &= ~bit
                location.dataOffset &= ~bit
                datas.append(location)
            } else {
                controls.append(location)
            }
        }
        func marked(_ location: StreamEntryLocation) -> StreamEntryLocation {
            var location = location
            location.headerOffset |= bit
            location.dataOffset |= bit
            return location
        }
        if !controls.isEmpty, try await control.readContents(
            at: controls, options: options, range: range, verifies: verifies, begin: begin, piece: piece, end: end
        ) { return true }
        if datas.isEmpty { return false }
        return try await data.readContents(
            at: datas, options: options, range: range, verifies: verifies, begin: { begin(marked($0)) }, piece: piece,
            end: { end(marked($0), $1) }
        )
    }
}

extension DebianPackage: RewalkableArchive {
    public func extractionSource(_ options: AEAExtractionOptions) throws(AEAError) -> any ChunkSource {
        data.source(options.read, heldBeyondDecoding: options.heldBuffers)
    }
}
