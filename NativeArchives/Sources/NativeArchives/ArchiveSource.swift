import Bytes
package import Disk
import NativeAEA
import NativeMacEncodings
import NativeZip

/// The file an archive is opened from, or the numbered parts of a split one (`NAME.EXT.001`, …), and the format it is.
///
/// Sets with rules of their own (RAR's volumes, ZIP's `.z01`) are their packages' to find: their files are opened by path,
/// and so are a ZIP's and a 7z's numbered parts. Numbered parts of anything else are read as one file here.
package struct ArchiveSource: Sendable {
    /// The file opened: one of ``parts``, for a split one.
    package let path: FilePath
    /// A split file's parts; `nil` for a file by itself, whatever its name.
    package let parts: SplitParts?
    /// The format; `nil` when neither the bytes nor the name says (a split file's is ``ArchiveFormat/splitFile`` then).
    package let format: ArchiveFormat?

    /// The archive's name, as a path beside its file: without a part's number.
    package var wholePath: FilePath { parts?.wholePath ?? path }

    /// Looks at the file at `path`, and for a name that's a part's, at the parts beside it.
    ///
    /// - Throws: ``ArchiveError/archiveFile(call:path:code:)`` when a file can't be opened or asked about;
    ///   ``ArchiveError/missingVolume(_:)`` when parts are missing from a set that wouldn't show it itself.
    package init(_ path: FilePath) throws(ArchiveError) {
        self.path = path
        guard let part = path.lastComponent.flatMap({ NumberedParts(fileName: $0.string) }), let found = try Self.parts(part, of: path) else {
            parts = nil
            format = try ArchiveFormat(detecting: path)
            return
        }
        parts = found
        let detected = try ArchiveFormat(detecting: found)
        switch detected {
        // Their headers say how long they are: what's missing is found, and named, as they're opened.
        case .zip?, .sevenZip?: break
        default:
            if let missing = part.missingPart(after: found) { throw .missingVolume(missing) }
        }
        format = detected ?? (found.paths.count > 1 ? .splitFile : nil)
    }

    /// The parts `path`, named as `part`, is one of; `nil` when it's an archive by itself.
    private static func parts(_ part: NumberedParts, of path: FilePath) throws(ArchiveError) -> SplitParts? {
        let own = part.number == 1 ? nil : try startingFormat(of: path)
        let found: SplitParts
        do throws(DiskError) {
            found = try part.parts(beside: path)
        } catch {
            switch error {
            case let .system("open", first, .noSuchFileOrDirectory):
                // No first part: a file that starts as an archive does is that archive (`backup.123`).
                // One whose name says no format, with no part beside it, is no part (`report.2024`).
                if own != nil { return nil }
                let whole = FilePath(part.wholeName).extension
                guard ArchiveFormat(magic: RawSpan(), pathExtension: whole) != nil || part.hasNeighbour(beside: path) else { return nil }
                throw .missingVolume(FilePath(first))
            case let .system(call, failed, code): throw .archiveFile(call: call, path: FilePath(failed), code: code.rawValue)
            default: throw .disk(error)
            }
        }
        if let own, let first = found.paths.first, try isWhole(path, own, beside: first) { return nil }
        // The next part, or one past a gap, that's a whole archive as the first is: numbered archives.
        if part.number == 1, let later = found.paths.dropFirst().first ?? part.laterPart(after: found),
           let format = try startingFormat(of: later), try isWhole(later, format, beside: path) { return nil }
        return found
    }

    /// The format a file's own first bytes say, whatever its name; `nil` for none.
    private static func startingFormat(of path: FilePath) throws(ArchiveError) -> ArchiveFormat? {
        try rethrowing(as: { ArchiveError(opening: path, $0) }) { () throws(DiskError) in
            let file = try InputFile(path)
            defer { file.close() }
            let head = try file.read(at: 0, count: min(ArchiveFormat.magicCount, file.count))
            return ArchiveFormat(magic: head.span.bytes, pathExtension: nil)
        }
    }

    /// Whether a later numbered file that starts as an archive of `format` does is one, beside `first`: numbered backups,
    /// not a set's parts. When `first` starts otherwise, the bytes are a set's that happen to look so.
    ///
    /// Formats that start each entry as they start themselves need more: a set's part can begin with an entry. They're
    /// archives when `first` ends as a whole one does.
    private static func isWhole(_ path: FilePath, _ format: ArchiveFormat, beside first: FilePath) throws(ArchiveError) -> Bool {
        guard try startingFormat(of: first) == format else { return false }
        switch format {
        case .zip: return ZipArchive.isWholeArchive(at: path) && ZipArchive.isWholeArchive(at: first)
        // Two blocks of zeros; the last entry's name.
        case .tar: return try end(of: first).allSatisfy { $0 == 0 }
        case .cpio: return try end(of: first).contains(Array("TRAILER!!!".utf8))
        // A 0 byte.
        case .lha: return try end(of: first).last == 0
        // `AA01` starts every entry, and nothing ends the archive.
        case .appleArchive: return try !startsWithAnEntry(path)
        default: return true
        }
    }

    /// The file's last 1,024 bytes.
    private static func end(of path: FilePath) throws(ArchiveError) -> [UInt8] {
        try rethrowing(as: { ArchiveError(opening: path, $0) }) { () throws(DiskError) in
            let file = try InputFile(path)
            defer { file.close() }
            let count = min(1024, file.count)
            return try file.read(at: file.count - count, count: count)
        }
    }

    /// Whether the file starts with a plain Apple Archive's entry rather than a compressed one's stream.
    private static func startsWithAnEntry(_ path: FilePath) throws(ArchiveError) -> Bool {
        try rethrowing(as: { ArchiveError(opening: path, $0) }) { () throws(DiskError) in
            let file = try InputFile(path)
            defer { file.close() }
            return try file.read(at: 0, count: min(3, file.count)) != Array("pbz".utf8)
        }
    }

    // MARK: Reading

    /// The file open for reading: a split one's parts as one.
    package func openFile() throws(ArchiveError) -> InputFile {
        try rethrowing(as: { ArchiveError(opening: path, $0) }) { () throws(DiskError) in
            if let parts { return try InputFile(parts: parts) }
            return try InputFile(path)
        }
    }

    /// The split file's parts as one mapping, joined in a temporary file: for readers that take one.
    func joined(_ parts: SplitParts) throws(ArchiveError) -> MappedFile {
        try rethrowing(as: { ArchiveError(opening: path, $0) }) { () throws(DiskError) in try MappedParts(paths: parts.paths).joined() }
    }
}

extension ArchiveError {
    /// Disk's error opening or reading the archive's own file: the call and `errno`, with the file's path (a message names
    /// the file, not Disk's path).
    init(opening path: FilePath, _ error: DiskError) {
        if case let .system(call, failed, code) = error {
            self = .archiveFile(call: call, path: failed.isEmpty ? path : FilePath(failed), code: code.rawValue)
        } else {
            self = error == .cancelled ? .cancelled : .disk(error)
        }
    }
}

extension ArchiveFormat {
    /// The format of a split file, from the first bytes of its parts together and its name without their numbers.
    ///
    /// - Returns: `nil` if neither says.
    init?(detecting parts: SplitParts) throws(ArchiveError) {
        let head: [UInt8]
        do throws(DiskError) {
            let file = try InputFile(parts: parts)
            defer { file.close() }
            head = try file.read(at: 0, count: min(max(Self.magicCount, MacEncodingFormat.detectionByteCount), file.count))
        } catch {
            throw ArchiveError(opening: parts.paths[0], error)
        }
        self.init(magic: head.span.bytes, pathExtension: parts.wholePath.extension, fileSize: parts.count)
    }
}

private extension [UInt8] {
    /// Whether `other`'s bytes are among these.
    func contains(_ other: [UInt8]) -> Bool {
        guard count >= other.count else { return false }
        return (0...(count - other.count)).contains { self[$0..<($0 + other.count)].elementsEqual(other) }
    }
}
