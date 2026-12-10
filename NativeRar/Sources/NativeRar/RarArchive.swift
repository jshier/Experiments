internal import Bytes
internal import Disk
internal import Synchronization
public import System

/// A RAR archive, opened: every volume found and mapped, its headers read, its entries listed. Read with
/// ``extract(into:options:observer:)``, ``verify(password:)``, and ``contents(of:)``.
///
/// ```swift
/// let archive = try RarArchive(path: FilePath("/tmp/a.part2.rar"))   // any volume of a set
/// defer { archive.close() }
/// for entry in archive.entries { print(entry.path, entry.size ?? 0) }
/// let summary = try await archive.extract(into: destination)
/// ```
///
/// Formats: RAR 5.0 and later (RAR5's container, compression algorithms 0 and 1: RAR 5–7). RAR 1.4–4.x archives throw
/// ``RarError/unsupportedVersion(_:)``.
///
/// Volumes: from any volume of a set (`name.partN.rar`, or `name.rar`, `name.r00`, …), the first is found by its
/// number, then each next by name; each is mapped once (Disk's `MappedFile`). A missing volume is
/// ``RarError/missingVolume(_:)``; one that isn't the set's (another number, another archive's, a split file that
/// doesn't continue) ``RarError/wrongVolume(_:)``.
///
/// Encryption: parsed, not yet decrypted. An archive whose headers are encrypted throws
/// ``RarError/passwordRequired(_:)`` (`"headers"`) without a password and ``RarError/unsupportedFeature(_:)`` with one;
/// encrypted files list (``needsPassword``) and fail the same way when read.
public struct RarArchive: Sendable {
    /// The archive's path, as given (a later volume's, if that's what was opened).
    public let path: FilePath
    let storage: ArchiveStorage

    /// Whether `bytes` start with a RAR signature: RAR5's (`Rar!\x1A\x07\x01\x00`), RAR 1.5–4.x's
    /// (`Rar!\x1A\x07\x00`), or RAR 1.4's (`RE~^`). Self-extracting archives start with their stub instead: opening
    /// one finds the signature past it.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        switch Signature.format(at: 0, in: bytes, count: bytes.byteCount) {
        case .rar50?: bytes.byteCount >= Signature.rar5Size && bytes.load(fromByteOffset: 7, as: UInt8.self) == 0
        case .rar15?, .rar14?: true
        default: false
        }
    }

    /// Opens the archive at `path`: maps it and every other volume of its set, and reads their headers.
    ///
    /// - Parameters:
    ///   - path: The archive, or any volume of a multi-volume set.
    ///   - password: For encrypted headers and data; `nil` if there's none.
    /// - Throws: ``RarError/disk(_:)`` if a volume can't be opened; ``RarError/notARarArchive``;
    ///   ``RarError/unsupportedVersion(_:)`` for RAR 1.4–4.x; ``RarError/truncated(_:)`` and
    ///   ``RarError/invalidHeader(_:)`` for damaged headers; ``RarError/missingVolume(_:)`` and
    ///   ``RarError/wrongVolume(_:)``; ``RarError/passwordRequired(_:)`` or ``RarError/unsupportedFeature(_:)`` for
    ///   encrypted headers.
    public init(path: FilePath, password: String? = nil) throws(RarError) {
        let volumes = try VolumeSet.volumes(from: path)
        if volumes[0].headers.headerEncryption != nil {
            throw Decryption.unavailable("headers", hasPassword: password != nil)
        }
        self.path = path
        storage = try ArchiveStorage(volumes: volumes, password: password)
    }

    /// Every entry, in the archive's order (a file split across volumes is one entry; service headers aren't entries).
    public var entries: RarEntries { RarEntries(catalog: storage.catalog) }

    /// The volumes' paths, the first first (one for an archive that isn't a volume set).
    public var volumePaths: [FilePath] { storage.volumePaths }

    /// Whether the main header says the archive is solid (files compressed as one stream; each file says it too).
    public var isSolid: Bool { storage.isSolid }

    /// Whether the main header says the archive is locked (it can't be changed by RAR).
    public var isLocked: Bool { storage.isLocked }

    /// Whether any entry's data is encrypted.
    public var hasEncryptedData: Bool { storage.catalog.records.contains { $0.flags.contains(.encrypted) } }

    /// Whether reading needs a password the archive wasn't opened with: some data is encrypted and there's none.
    public var needsPassword: Bool { hasEncryptedData && storage.password == nil }

    /// The memory the open archive keeps for its entries: the catalog's arrays and the streams' map (for tests).
    package var catalogBytes: Int {
        storage.catalog.footprint + storage.streamStarts.capacity * MemoryLayout<Int>.stride
    }

    /// Ends this copy's use of the archive. (The mappings go with the last copy.)
    public func close() {}

    /// The archive comment, if there is one (a `CMT` service header, decoded and checked against its checksum).
    ///
    /// - Throws: As ``contents(of:)`` does for the comment's data.
    public func comment() throws(RarError) -> String? {
        guard let comment = storage.catalog.comment else { return nil }
        // unrar's `MAXCMTSIZE`: a larger comment isn't read.
        guard let size = storage.catalog.size(comment), size <= 0x40000 else { return nil }
        let single = ArchiveStorage(single: comment, of: storage)
        let bytes = try single.readEntry(0, limit: 0x40000)
        // unrar shows it up to a Ctrl-Z, and as UTF-8.
        let end = bytes.firstIndex(of: 0x1A) ?? bytes.count
        return String(decoding: bytes[..<RarNames.validUTF8Prefix(bytes.span.bytes.extracting(0..<end))], as: UTF8.self)
    }

    /// The data of `entry` (a file's contents, or a file copy's: its source's), checked against its checksum.
    ///
    /// Decodes the entry's solid stream from its start up to the entry: in a solid archive, every file before it too.
    /// For many entries, extraction decodes each stream once.
    ///
    /// - Throws: As extraction does for the entry's data; ``RarError/unsupportedFeature(_:)`` for a file over 4 GiB.
    public func contents(of entry: RarEntry) throws(RarError) -> [UInt8] {
        guard entry.index < storage.catalog.count else { return [] }
        var index = entry.index
        if entry.kind == .fileCopy {
            // The last file before it at its target's path (as extraction copies it).
            guard let source = storage.copySource(of: index) else { throw .missingLinkSource(entry.path, entry.linkTarget ?? "") }
            index = source
        }
        guard storage.catalog.kind(index) == .file else { return [] }
        return try storage.readEntry(index, limit: 1 << 32)
    }
}

/// What every copy of an archive shares: the volumes' mappings, the catalog, and the password.
final class ArchiveStorage: Sendable {
    let volumes: [MappedFile]
    let volumePaths: [FilePath]
    let catalog: Catalog
    let password: String?
    let isSolid: Bool
    let isLocked: Bool
    /// For each entry, the first entry of its decoding stream (itself for a stored file, a directory, or a file that
    /// starts a stream).
    let streamStarts: [Int]

    init(volumes: [OpenedVolume], password: String?) throws(RarError) {
        self.volumes = volumes.map(\.file)
        volumePaths = volumes.map(\.path)
        catalog = try Catalog(volumes)
        self.password = password
        isSolid = volumes[0].headers.main.isSolid
        isLocked = volumes[0].headers.main.isLocked
        streamStarts = Self.streams(catalog)
    }

    /// Which compressed files continue the stream of the one before: a compressed file with the solid flag continues
    /// the last compressed file's stream (stored files, directories, and links don't touch it); any other starts one.
    static func streams(_ catalog: Catalog) -> [Int] {
        var starts = [Int](repeating: 0, count: catalog.count)
        var current = -1
        for index in 0..<catalog.count {
            starts[index] = index
            guard isCompressed(catalog, index) else { continue }
            if catalog.records[index].compression & 0x40 != 0, current >= 0 {
                starts[index] = current
            } else {
                current = index
            }
        }
        return starts
    }

    /// Whether `index` is a file whose data goes through the decoder.
    static func isCompressed(_ catalog: Catalog, _ index: Int) -> Bool {
        let record = catalog.records[index]
        return record.kind == .file && (record.compression >> 7) & 7 != 0 && record.redirection == 0
    }

    func isInStream(_ index: Int) -> Bool { Self.isCompressed(catalog, index) }

    func streamStart(of index: Int) -> Int { streamStarts[index] }

    /// The file a file copy at `index` copies, its target resolved as extraction resolves it (``RarPaths/target(_:)``):
    /// the last entry before it at that path in the destination, followed through hard links and copies to a file; or
    /// `nil`. A lookup in an index of the entries by path, made on the first call.
    func copySource(of index: Int) -> Int? {
        entriesByPath.withLock { entries in
            let built = entries ?? Self.entriesByPath(catalog)
            entries = built
            return Self.resolve(index, in: built, catalog)
        }
    }

    /// Whether the file copy at `index` names only later entries: nothing before it at its target's path, something
    /// after (unrar: "You need to unpack the entire archive to create file reference entries"). It fails, as
    /// ``RarArchive/contents(of:)`` fails for it; a copy of a path no entry has may copy what's in the destination.
    func copiesLaterEntry(_ index: Int) -> Bool {
        entriesByPath.withLock { entries in
            let built = entries ?? Self.entriesByPath(catalog)
            entries = built
            guard let text = catalog.linkTarget(index), let path = RarPaths.target(text), let candidates = built[path] else { return false }
            return candidates.allSatisfy { $0 > index }
        }
    }

    /// Entries (files, hard links, file copies; not older versions) by their path in the destination
    /// (``RarPaths/destination(_:)``), each path's in archive order: made on the first ``copySource(of:)``.
    private let entriesByPath = Mutex<[[UInt8]: [Int]]?>(nil)

    private static func entriesByPath(_ catalog: Catalog) -> [[UInt8]: [Int]] {
        var entries: [[UInt8]: [Int]] = [:]
        for index in 0..<catalog.count where catalog.version(index) == nil {
            switch catalog.kind(index) {
            case .file, .hardLink, .fileCopy:
                if let path = catalog.withPath(index, { RarPaths.destination($0) }) { entries[path, default: []].append(index) }
            default:
                break
            }
        }
        return entries
    }

    /// Follows `index`'s target back to a file: each step goes to an earlier entry, so it ends.
    private static func resolve(_ index: Int, in entries: [[UInt8]: [Int]], _ catalog: Catalog) -> Int? {
        var at = index
        while true {
            guard let text = catalog.linkTarget(at), let path = RarPaths.target(text), let candidates = entries[path] else { return nil }
            // The last of them before `at`.
            var low = 0, high = candidates.count
            while low < high {
                let middle = (low + high) / 2
                if candidates[middle] < at { low = middle + 1 } else { high = middle }
            }
            guard low > 0 else { return nil }
            at = candidates[low - 1]
            switch catalog.kind(at) {
            case .file: return at
            case .hardLink, .fileCopy: continue
            default: return nil
            }
        }
    }

    /// Calls `body` with bytes of volume `volume`'s mapping.
    @inline(__always)
    func withBytes<R, E: Error>(volume: Int, _ range: Range<Int>, _ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        // Unsafe: the mapping's bytes in `range`. Safe: every piece's range was checked against its volume's size when
        // its header was read, and `self` keeps the mapping alive past the call (the span doesn't escape it).
        let span = unsafe RawSpan(_unsafeBytes: volumes[volume].buffer(range))
        return try body(span)
    }

    /// Asks for volume `volume`'s bytes in `range` to be read in ahead of use (Disk's `MappedFile.willNeed`).
    func willNeed(volume: Int, _ range: Range<Int>) {
        volumes[volume].willNeed(range)
    }

    /// Why `index`'s data can't be read before anything is decoded (encryption, an unsupported compression, a stream
    /// that one of those breaks), or `nil`.
    func failure(of index: Int) -> RarError? {
        if let error = ownFailure(index, named: false) { return error }
        // A solid file after one that can't be decoded can't be either.
        let start = streamStarts[index]
        if start != index {
            for earlier in start..<index where isInStream(earlier) && streamStarts[earlier] == start {
                if let error = ownFailure(earlier, named: true) { return error }
            }
        }
        return nil
    }

    private func ownFailure(_ index: Int, named: Bool) -> RarError? {
        let record = catalog.records[index]
        let name = named ? catalog.path(index) : ""
        if record.flags.contains(.encrypted) { return Decryption.unavailable(name, hasPassword: password != nil) }
        if let unsupported = Catalog.dictionary(record).unsupported { return .unsupportedMethod(name, unsupported) }
        return nil
    }

    /// Entry `index`'s data whole (a file for `contents(of:)`, the comment), at most `limit` bytes: its stream decoded
    /// from its start.
    func readEntry(_ index: Int, limit: Int) throws(RarError) -> [UInt8] {
        let path = catalog.path(index)
        if let error = failure(of: index) { throw error.named(path) }
        var reader = DataReader(archive: self)
        do throws(RarError) {
            let stream = streamStart(of: index)
            if isInStream(index), stream != index {
                // The stream's files before it, read past.
                for earlier in stream..<index where isInStream(earlier) && streamStarts[earlier] == stream {
                    try reader.start(earlier, continuing: earlier != stream)
                    try reader.drain()
                }
            }
            try reader.start(index, continuing: isInStream(index) && index != stream)
            let expected = catalog.size(index).map { Int(clamping: $0) }
            guard expected ?? 0 <= limit else { throw .unsupportedFeature("a file of \(expected ?? 0) bytes read whole") }
            var bytes: [UInt8] = []
            // Room for what the header claims, up to what its packed data could plausibly hold: grown as it comes.
            bytes.reserveCapacity(min(expected ?? 0, 1 << 20))
            var checksum = DataChecksum(catalog, index)
            while true {
                let before = bytes.count
                var more = true
                try bytes.append(writingUpTo: 1 << 20) { (output: inout OutputRawSpan) throws(RarError) in
                    while output.freeCapacity > 0 {
                        more = try reader.read(into: &output)
                        if !more { break }
                    }
                }
                checksum.update(bytes.span.bytes.extracting(before..<bytes.count))
                guard bytes.count <= limit else { throw .unsupportedFeature("a file of more than \(limit) bytes read whole") }
                if !more { break }
            }
            try checksum.check()
            return bytes
        } catch {
            throw error.named(path)
        }
    }

    /// `other` with another password.
    fileprivate init(sharing other: ArchiveStorage, password: String) {
        volumes = other.volumes
        volumePaths = other.volumePaths
        catalog = other.catalog
        self.password = password
        isSolid = other.isSolid
        isLocked = other.isLocked
        streamStarts = other.streamStarts
    }

    /// A storage for one record of `other`'s volumes (the comment's data, read as a file).
    init(single record: EntryRecord, of other: ArchiveStorage) {
        volumes = other.volumes
        volumePaths = other.volumePaths
        catalog = Catalog(single: record, of: other.catalog)
        password = other.password
        isSolid = false
        isLocked = other.isLocked
        streamStarts = [0]
    }
}

extension ArchiveStorage {
    /// This storage, or one sharing its volumes and catalog with `password` instead (when given and different).
    func with(password other: String?) -> ArchiveStorage {
        guard let other, other != password else { return self }
        return ArchiveStorage(sharing: self, password: other)
    }
}
