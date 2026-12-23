import Bytes
public import Disk

/// An installer package (`.pkg`, `.mpkg`), read, never installed: a XAR archive of one component (`PackageInfo`, `Bom`,
/// `Payload`, `Scripts`), or of several, each in a folder of its own, with a `Distribution` beside them (`productbuild`'s).
///
/// A component's `Payload` (or `LargeSegmentedPayload`, `pkgbuild --large-payload`'s) and `Scripts` are archives themselves: cpio,
/// plain, compressed (gzip by default), or in `pbz` blocks (`pbzx`, `pbze`). They're ``payloads`` here, each to be extracted into the
/// folder it's named for; ``members`` is the rest. Together that's the layout `pkgutil --expand-full` gives.
///
/// **Each payload is an archive of its own**, never one stream with the others: every component numbers its files from device 0 and
/// inode 0, so hard links, found by those, would cross from one component to another.
///
/// Nothing is run and nothing is installed. The package's signature isn't checked, as a plain XAR archive's isn't.
public final class InstallerPackage: Sendable {
    /// A payload or a component's scripts, extracted as a folder.
    public struct Payload: Sendable {
        /// Its folder, from the package's top (`App.pkg/Payload`): a member's path, UTF-8 or not.
        public let folder: [UInt8]
        /// The cpio it is, sharing the package's file.
        ///
        /// Fails with ``AEAError/unsupportedArchive(_:)`` for one the XAR archive compresses too (`pkgutil` refuses it as well), and
        /// ``AEAError/invalidArchive(_:)`` for bytes that start no form of cpio this reads, or for a component's second of one name.
        public let archive: Result<StreamArchive, AEAError>
    }

    /// The package's path.
    public let path: FilePath
    /// Everything but the payloads, which are folders here: as `pkgutil` gives them, folders are 0755 with the time they're extracted,
    /// and files the table of contents gives no mode (`Distribution`, `PackageInfo`) 0644.
    public let members: XARArchive
    /// ``XARArchive/uncheckedMembers`` of the whole package, its payloads among them.
    public let uncheckedMembers: (count: Int, style: String)
    /// The payloads and scripts, in the table of contents' order.
    public let payloads: [Payload]
    /// Where the package ends, by its table of contents (``XARArchive/end``).
    public let end: Int
    /// The package's file, which the payloads are read from.
    private let file: InputFile

    /// The most payloads a package may have.
    public static let maximumPayloadCount = 1 << 14

    /// Opens the package at `path`.
    ///
    /// - Throws: ``XARError``, as ``XARArchive/init(path:maximumTOCSize:)`` does; ``XARError/limitExceeded(_:)`` past
    ///   ``maximumPayloadCount``. A payload this can't read fails alone (``Payload/archive``).
    public convenience init(path: FilePath) throws(XARError) {
        let (file, mapping) = try rethrowing(as: { XARError.disk($0) }) { () throws(DiskError) in
            let mapping = try MappedFile(path: path)
            return try (InputFile(path), mapping)
        }
        try self.init(file: file, mapping: mapping, path: path)
    }

    /// The size of the members `pkgbuild --large-payload` cuts a file over 8 GB into (each a cpio member under the file's name).
    static let largeMemberSize = 1 << 30

    /// ``init(path:)`` for a package the caller opened, named `path`: `file` and `mapping` are the same bytes (a split one's parts,
    /// and those parts joined). The file is the package's to close from here on, also when this throws.
    public convenience init(file: InputFile, mapping: MappedFile, path: FilePath) throws(XARError) {
        try self.init(file: file, mapping: mapping, path: path, largeMemberSize: Self.largeMemberSize)
    }

    /// ``init(file:mapping:path:)`` with another size for a large file's members, for tests of files that take less than 8 GB.
    package init(file: InputFile, mapping: MappedFile, path: FilePath, largeMemberSize: Int) throws(XARError) {
        do throws(XARError) {
            var archive = try XARArchive(file: mapping, path: path)
            end = archive.end
            uncheckedMembers = archive.uncheckedMembers
            payloads = try Self.takePayloads(of: &archive, file: file, largeMemberSize: largeMemberSize)
            members = archive
        } catch {
            file.close()
            throw error
        }
        self.file = file
        self.path = path
    }

    /// Closes the package's file: the end of reading it. Safe to call more than once.
    public func close() {
        file.close()
    }

    /// Whether a member of a component named `name` is an archive.
    private static func isPayload(_ name: RawSpan) -> Bool {
        name.bytesEqual(("Payload" as StaticString).bytes) || name.bytesEqual(("Scripts" as StaticString).bytes)
            || name.bytesEqual(("LargeSegmentedPayload" as StaticString).bytes)
    }

    /// Finds the payloads (the files ``isPayload(_:)`` names beside a `PackageInfo`: a product's `Resources` may hold a `Scripts` of its
    /// own), and makes each a folder in `archive`, whose other members get the modes and times `pkgutil` gives them.
    private static func takePayloads(of archive: inout XARArchive, file: InputFile, largeMemberSize: Int) throws(XARError) -> [Payload] {
        let catalog = archive.catalog
        var components: Set<Int32> = []
        for record in catalog.records where record.kind == .file && record.problem == .none && catalog.text(record.name).bytesEqual(("PackageInfo" as StaticString).bytes) {
            components.insert(record.parent)
        }
        var payloads: [Payload] = []
        var folders: Set<[UInt8]> = []
        for (index, record) in catalog.records.enumerated() {
            switch record.kind {
            case .directory:
                archive.catalog.records[index].mode = 0o755
                archive.catalog.records[index].modification = nil
                archive.catalog.records[index].access = nil
            case .file:
                archive.catalog.records[index].mode = record.mode ?? 0o644
                guard record.problem == .none, components.contains(record.parent), let data = record.data, isPayload(catalog.text(record.name)) else { continue }
                guard payloads.count < maximumPayloadCount else { throw .limitExceeded("list of payloads") }
                var folder: [UInt8] = []
                catalog.appendPath(of: index, to: &folder)
                let isFirst = folders.insert(folder).inserted
                payloads.append(Payload(folder: folder, archive: Result { () throws(AEAError) in
                    guard isFirst else { throw .invalidArchive("two members named \(String(decoding: folder, as: UTF8.self))") }
                    let isSegmented = catalog.text(record.name).bytesEqual(("LargeSegmentedPayload" as StaticString).bytes)
                    return try open(data, named: folder, in: archive, file: file, memberSize: isSegmented ? largeMemberSize : nil)
                }))
                // An archive, and so a folder: made with the members, its own entry for its root setting its mode.
                archive.catalog.records[index].kind = .directory
                archive.catalog.records[index].mode = 0o755
                archive.catalog.records[index].modification = nil
                archive.catalog.records[index].access = nil
                archive.catalog.records[index].data = nil
                archive.catalog.records[index].attributes = 0..<0
            default: break
            }
        }
        return payloads
    }

    /// The archive that is the member `data` describes.
    private static func open(
        _ data: XARDataRef, named folder: [UInt8], in archive: XARArchive, file: InputFile, memberSize: Int?
    ) throws(AEAError) -> StreamArchive {
        let name = String(decoding: folder, as: UTF8.self), catalog = archive.catalog
        guard data.encoding == .none else {
            let encoding = String(decoding: catalog.text(data.encodingName), as: UTF8.self)
            throw .unsupportedArchive("'\(name)', compressed by the XAR archive too (\(encoding)),")
        }
        guard data.length == data.size else { throw .invalidArchive("the size of \(name)") }
        // Within the file: the catalog's check (``XARProblem/outsideHeap``).
        let start = archive.heapStart + data.offset
        let digest = [UInt8](copying: catalog.text(data.archived.digest))
        let checksum = data.archived.kind.map { RangeChecksum(kind: $0, digest: digest, what: "the checksum of \(name)") }
        return try StreamArchive(payload: file, path: archive.path, range: start..<(start + data.length), checksum: checksum, memberSize: memberSize)
    }
}
