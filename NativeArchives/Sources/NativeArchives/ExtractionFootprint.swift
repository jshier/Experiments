import Bytes
import Disk
import NativeRar

/// The paths extracting an archive makes, as the volume compares names, known when the archive is opened: for
/// archives extracted together into one directory (`unwrap extract -d DIR A B C`). Two whose footprints don't meet
/// can't change each other's results, however their writes interleave; two that may meet run in turn, so an item both
/// make is decided as when one ran after the other (`--existing fail` fails the later, `skip` keeps the earlier,
/// `replace` keeps the later).
///
/// Paths are where each entry is written, as the format's extraction cleans its name (Disk's `EntryPath.sanitize`:
/// `..`, empty, and `.` components dropped; RAR's `ConvertPath` first), compared as APFS compares names by default:
/// case-insensitively and up to Unicode canonical equivalence (`CaseFolding`'s canonical caseless form, as `-i`
/// matches names). On a case-sensitive volume that only finds more meetings than there are, which costs parallelism,
/// never results.
///
/// Two meet when an item (a file, link, anything but a folder) is in both, or one's item is a folder of the other's,
/// or one has a folder entry (whose metadata it sets after writing what's inside) where the other makes anything
/// inside or makes that folder too. Folders that neither has an entry for don't meet: an existing folder is reused
/// whatever the policy, and nothing sets their metadata.
package struct ExtractionFootprint: Sendable {
    /// Files, links, and other non-folders, by path.
    fileprivate var items: Set<String> = []
    /// Every folder an entry lies in, and folder entries.
    fileprivate var directories: Set<String> = []
    /// Folder entries: their metadata is set when the extraction ends.
    fileprivate var directoryEntries: Set<String> = []

    /// Nothing: an archive that made nothing (it failed to open).
    package init() {}

    /// The footprint of `archive`'s whole catalog (a selection only makes fewer items) extracted with `options`, or
    /// `nil` when its paths aren't known without reading it through (the stream formats: `.aea`, `.aar`, `.xip`, tar,
    /// cpio) or come from elsewhere (a Mac encoding's file named after the archive with `archiveUtility`): those may
    /// meet anything.
    ///
    /// - Throws: The format's error for a damaged directory; a cancellation.
    package static func of(_ archive: Archive, options: ArchiveOptions = .init()) async throws(ArchiveError) -> ExtractionFootprint? {
        let format = archive.format
        switch format {
        case .zip, .sevenZip, .rar, .stuffIt, .lha, .cabinet, .tnef, .xar, .compressedFile, .splitFile: break
        case .macEncoded: if options.archiveUtility { return nil }
        case .appleEncryptedArchive, .appleArchive, .xip, .tar, .cpio, .debianPackage, .rpm, .ar, .installerPackage: return nil
        }
        let catalog = try await archive.catalog()
        var footprint = ExtractionFootprint()
        footprint.items.reserveCapacity(catalog.count)
        for item in catalog {
            // Where it's written; nothing when its name cleans to nothing.
            guard let destination = destination(of: item.path, format: format) else { continue }
            // Unsafe: the destination's bytes, folded within the call.
            let path = String(decoding: destination.withUnsafeBytes { unsafe CaseFolding.folded($0) }, as: UTF8.self)
            if item.kind == .directory {
                footprint.directories.insert(path)
                footprint.directoryEntries.insert(path)
            } else {
                footprint.items.insert(path)
            }
            // Its folders: `a/b/c` lies in `a/b` and `a`.
            var end = path.endIndex
            while let slash = path[..<end].lastIndex(of: "/") {
                guard footprint.directories.insert(String(path[..<slash])).inserted else { break }
                end = slash
            }
        }
        return footprint
    }

    /// `path` as `format`'s extraction writes it, relative to the destination; `nil` when nothing is left.
    private static func destination(of path: ArchivePath, format: ArchiveFormat) -> [UInt8]? {
        if format == .rar { return RarArchive.destinationPath(of: path.bytes) }
        var output = [UInt8](repeating: 0, count: path.count)
        do throws(DiskError) {
            let bytes = path.bytes
            let sanitized = try output.withOutputRawSpan(overwritingFrom: 0) { span throws(DiskError) in
                try EntryPath.sanitize(bytes, into: &span)
            }
            guard sanitized.count > 0 else { return nil }
            output.removeLast(output.count - sanitized.count)
            return output
        } catch {
            // Too long to extract: it fails there, making nothing.
            return nil
        }
    }

    /// Whether extracting the two archives may make or need one path, or one may change the metadata of a folder the
    /// other writes into.
    package func meets(_ other: ExtractionFootprint) -> Bool {
        !items.isDisjoint(with: other.items) || !items.isDisjoint(with: other.directories) || !directories.isDisjoint(with: other.items)
            || !directoryEntries.isDisjoint(with: other.directories) || !other.directoryEntries.isDisjoint(with: directories)
    }
}

/// The footprints of archives extracted together, indexed by path, so each archive's meetings are found once, as it's
/// added, at a cost in proportion to its own paths (comparing every pair of footprints costs in proportion to the
/// archives' count squared: 200 archives of 500 entries spent seconds there).
package struct ExtractionFootprintIndex: Sendable {
    /// Who has each item, folder, and folder entry (an archive's number, as ``add(_:as:)`` was given it).
    private var itemOwners: [String: [Int]] = [:]
    private var directoryOwners: [String: [Int]] = [:]
    private var entryOwners: [String: [Int]] = [:]

    package init() {}

    /// Adds `footprint` as archive `id`'s.
    ///
    /// - Returns: The archives added before whose footprints meet it (as ``ExtractionFootprint/meets(_:)`` says).
    package mutating func add(_ footprint: ExtractionFootprint, as id: Int) -> Set<Int> {
        var met: Set<Int> = []
        // An item against others' items and folders.
        for path in footprint.items {
            if let owners = itemOwners[path] { met.formUnion(owners) }
            if let owners = directoryOwners[path] { met.formUnion(owners) }
        }
        // A folder against others' items and folder entries (a plain folder that both make doesn't meet).
        for path in footprint.directories {
            if let owners = itemOwners[path] { met.formUnion(owners) }
            if let owners = entryOwners[path] { met.formUnion(owners) }
        }
        // A folder entry against others' folders (their entries among them).
        for path in footprint.directoryEntries {
            if let owners = directoryOwners[path] { met.formUnion(owners) }
        }
        for path in footprint.items {
            itemOwners[path, default: []].append(id)
        }
        for path in footprint.directories {
            directoryOwners[path, default: []].append(id)
        }
        for path in footprint.directoryEntries {
            entryOwners[path, default: []].append(id)
        }
        return met
    }
}
