internal import Bytes
internal import BytesCrypto
public import Disk
internal import Synchronization

/// A 7z archive, opened: its header read, its entries listed. Read with ``extract(into:options:observer:)``,
/// ``verify()``, and ``contents(of:)``.
///
/// ```swift
/// let archive = try SevenZipArchive(path: FilePath("/tmp/a.7z"))
/// defer { archive.close() }
/// for entry in archive.entries { print(entry.path, entry.size) }
/// let summary = try await archive.extract(into: destination)
/// ```
///
/// The file is mapped (Disk's `MappedFile`) and read in place. Copies share the mapping, which goes with the last of
/// them; ``close()`` ends this copy's use of the decoders' memory.
///
/// A set of volumes (`NAME.7z.001`, `NAME.7z.002`, …: `7zz a -v100m`) opens from any of its files, as the one archive the
/// volumes make end to end: each is mapped and read in place too.
///
/// A self-extractor (7-Zip's `.exe`, or a program for Linux or the Mac) opens as the archive in it (``isSelfExtractor(_:)``).
///
/// Encryption: an archive whose header is encrypted (`7zz a -mhe=on -p…`) needs the password to open at all
/// (``SevenZipError/passwordRequired(_:)`` without one, ``SevenZipError/incorrectPassword(_:)`` with a wrong one: the
/// header fails to decode or its CRC). One whose data alone is encrypted opens and lists without it: ``needsPassword``
/// says so, and ``checkPassword()`` tells a wrong password from a plausible or proven one before anything is extracted.
/// Once the password is proven (``isPasswordVerified``), failures in encrypted data are reported as damage.
public struct SevenZipArchive: Sendable {
    /// The archive's path, as given.
    public let path: FilePath
    /// The files it's read from: ``path``, or every volume of its set, in order.
    public var volumes: [FilePath] { volumeSet?.paths ?? [path] }
    /// The set of volumes it's read from; `nil` for one file. Files numbered after them that lie past the archive's end
    /// aren't among them: another set's, left behind.
    private let volumeSet: SplitParts?
    let storage: ArchiveStorage

    /// Whether `bytes` start with 7z's signature (`7z` 0xBC 0xAF 0x27 0x1C): `false` for fewer than 6 bytes.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        SignatureHeader.hasMagic(bytes)
    }

    /// The signature header's fields, parsed and checked as opening the archive does: for tests (the record itself
    /// can't be `package`: its generated members use Bytes' types, imported `internal`).
    package static func signatureFields(
        _ bytes: RawSpan
    ) throws(SevenZipError) -> (major: UInt8, minor: UInt8, nextHeaderOffset: UInt64, nextHeaderSize: UInt64, nextHeaderCRC: UInt32) {
        let header = try SignatureHeader.parse(bytes)
        return (header.major, header.minor, header.nextHeaderOffset, header.nextHeaderSize, header.nextHeaderCRC)
    }

    /// Opens the archive at `path`: maps it and reads its header (decrypting it with `password` if it's encrypted).
    ///
    /// A file named `….001` (`.002`, …) whose archive isn't all in it is opened with the set's other volumes; one that is
    /// a whole archive is just that, whatever its name and neighbours.
    ///
    /// - Parameters:
    ///   - path: The archive, or any volume of it.
    ///   - password: For encrypted headers and data; `nil` if there's none.
    /// - Throws: ``SevenZipError/disk(_:)`` if the file can't be opened; ``SevenZipError/notA7zArchive``;
    ///   ``SevenZipError/truncated(_:)`` if the header is past the file's end, ``SevenZipError/missingVolume(_:)`` if it's
    ///   past the end of the volumes there are, or the first isn't there;
    ///   ``SevenZipError/invalidHeader(_:)`` for a damaged header; ``SevenZipError/passwordRequired(_:)`` and
    ///   ``SevenZipError/incorrectPassword(_:)`` (`"header"`) for an encrypted header; ``SevenZipError/unsupportedMethod(_:_:)``
    ///   and ``SevenZipError/unsupportedFeature(_:)`` for a header this reader can't decode.
    public init(path: FilePath, password: String? = nil) throws(SevenZipError) {
        let file = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in try MappedFile(path: path) }
        self.path = path
        let password = password.map(AESProperties.passwordBytes)
        do throws(SevenZipError) {
            storage = try ArchiveStorage.open(MappedParts(file), password: password)
            volumeSet = nil
        } catch {
            // A program with the archive after it.
            if error == .notA7zArchive, let start = SelfExtractor.archiveStart(file.bytes) {
                storage = try ArchiveStorage.open(MappedParts([.init(file: file, range: start..<file.count)]), password: password)
                volumeSet = nil
                return
            }
            // Not all of an archive: a volume of a set, if it's named as one.
            guard error == .notA7zArchive || error == .truncated("the header") || error == .truncated("the signature header"),
                  let set = try Self.volumes(of: path, isStart: error != .notA7zArchive) else { throw error }
            (storage, volumeSet) = try Self.open(set, password: password)
        }
    }

    /// Opens the set of volumes the caller found (`NumberedParts.parts(beside:)`), as ``init(path:password:)`` does what it
    /// finds: nothing more is looked for.
    ///
    /// - Parameters:
    ///   - path: The volume the user chose.
    ///   - volumes: Every volume, in order.
    ///   - password: For encrypted headers and data; `nil` if there's none.
    /// - Throws: As ``init(path:password:)``.
    public init(path: FilePath, volumes: SplitParts, password: String? = nil) throws(SevenZipError) {
        self.path = path
        (storage, volumeSet) = try Self.open(volumes, password: password.map(AESProperties.passwordBytes))
    }

    /// Opens the archive `parts` make, for tests: the same bytes cut anywhere, without a file for each part.
    public init(parts: MappedParts, path: FilePath, password: String? = nil) throws(SevenZipError) {
        self.path = path
        volumeSet = nil
        storage = try ArchiveStorage.open(parts, password: password.map(AESProperties.passwordBytes))
    }

    /// The volumes of the set `path` is named as one of; `nil` when it isn't, or when it starts an archive (`isStart`)
    /// without being the first.
    private static func volumes(of path: FilePath, isStart: Bool) throws(SevenZipError) -> SplitParts? {
        guard let name = path.lastComponent, let part = NumberedParts(fileName: name.string), !isStart || part.number == 1 else { return nil }
        do throws(DiskError) {
            return try part.parts(beside: path)
        } catch {
            if case let .system("open", path: first, .noSuchFileOrDirectory) = error { throw .missingVolume(first) }
            throw SevenZipError(error)
        }
    }

    /// Opens a set of volumes as one archive, with the volumes it's in.
    private static func open(_ set: SplitParts, password: SecretBytes?) throws(SevenZipError) -> (ArchiveStorage, SplitParts) {
        let parts = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in try MappedParts(paths: set.paths) }
        do throws(SevenZipError) {
            let storage = try ArchiveStorage.open(parts, password: password)
            // The header is the archive's end: what starts past it isn't its.
            var count = set.paths.count
            while count > 1, parts.start(ofPart: count - 1) >= storage.end { count -= 1 }
            return (storage, count == set.paths.count ? set : set.prefix(count))
        } catch {
            switch error {
            case .truncated:
                // Its header says it's longer: a volume was cut short, or the next one, which there must be, isn't here.
                throw set.cutPart.map { .shortVolume($0.string) } ?? .missingVolume(NumberedParts.path(after: set).string)
            case let .invalidHeader(what): throw .invalidHeader(set.explaining(what))
            default: throw error
            }
        }
    }

    /// Every entry, in the archive's order.
    public var entries: SevenZipEntries { storage.entries }

    /// Whether the header was encrypted (it was decrypted with the password given to open it).
    public var hasEncryptedHeader: Bool { storage.headerEncrypted }

    /// Whether any entry's data is encrypted.
    public var hasEncryptedData: Bool { storage.database.folders.contains(where: \.isEncrypted) }

    /// Whether extraction needs a password the archive wasn't opened with: some data is encrypted and there's none.
    public var needsPassword: Bool { hasEncryptedData && storage.password == nil }

    /// The number of folders (7-Zip's "blocks": each a run of files compressed together).
    public var folderCount: Int { storage.database.folders.count }

    /// Whether the password the archive was opened with decrypts its data: `false` if it doesn't (a wrong password, or
    /// damage: 7z can't tell them apart), `true` if it does or may, `nil` if no data is encrypted or there's no password.
    ///
    /// When an encrypted folder starts with a file of at most 4 MiB that has a CRC, the smallest such file is decoded
    /// and checked: a `true` then is proof, and ``isPasswordVerified`` becomes `true`. Otherwise only the first bytes of
    /// the first encrypted folder are decoded: a `true` says they can be the start of its coder's stream, and the data's
    /// CRCs are the proof, at extraction.
    ///
    /// - Throws: What isn't about the password: ``SevenZipError/unsupportedMethod(_:_:)`` or
    ///   ``SevenZipError/unsupportedFeature(_:)`` when no encrypted folder can be decoded (named after the folder's
    ///   first entry), and ``SevenZipError/invalidHeader(_:)``.
    public func checkPassword() throws(SevenZipError) -> Bool? {
        guard storage.password != nil else { return nil }
        let database = storage.database
        let encrypted = database.folders.indices.filter { database.folders[$0].isEncrypted }
        guard !encrypted.isEmpty else { return nil }
        // The folders this reader can decode: if none, why not.
        var decodable: [Int] = []
        var unsupported: (folder: Int, error: SevenZipError)?
        for index in encrypted {
            do throws(SevenZipError) {
                try FolderDecoder.check(database.folders[index], in: database, hasPassword: true)
                decodable.append(index)
            } catch {
                if unsupported == nil { unsupported = (index, error) }
            }
        }
        guard let firstDecodable = decodable.first else {
            let (folder, error) = unsupported!
            throw error.named(storage.entries.first { $0.folder == folder }?.path ?? "", encrypted: false)
        }
        // The smallest first file with a CRC, small enough to decode here.
        var proof: (folder: Int, size: Int, crc: UInt32)?
        for index in decodable {
            guard let substream = database.folders[index].substreams.first, let crc = database.substreamCRCs[substream] else { continue }
            let size = database.substreamSizes[substream]
            guard size > 0, size <= Self.passwordProofLimit, size < proof?.size ?? .max else { continue }
            proof = (index, size, crc)
        }
        let decoder = FolderDecoder(archive: storage)
        do throws(SevenZipError) {
            guard let proof else {
                let stream = try decoder.start(firstDecodable)
                let scratch = RawStorage(byteCount: 64)
                // Unsafe: the scratch storage's bytes, to decode into. Safe: within its 64 bytes, and it outlives the call.
                try unsafe scratch.withOutputRawSpan(overwriting: 0..<64) { output throws(SevenZipError) in
                    try stream.fill(&output)
                }
                return true
            }
            let stream = try decoder.start(proof.folder)
            let scratch = RawStorage(byteCount: 1 << 16)
            var crc: UInt32 = 0
            var read = 0
            while read < proof.size {
                let count = min(scratch.byteCount, proof.size - read)
                // Unsafe: the scratch storage's bytes, to decode into. Safe: `count` is within it, and it outlives the call.
                let decoded = try unsafe scratch.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
                    try stream.fill(&output)
                    return output.byteCount
                }
                guard decoded == count else { throw .decoding(.insufficientData, "") }
                crc = CRC32.checksum(scratch.bytes(0..<count), continuing: crc)
                read += count
            }
            guard crc == proof.crc else { return false }
            storage.verifyPassword()
            return true
        } catch {
            switch error {
            // What a wrong key's garbage does (or damage).
            case .decoding, .crcMismatch, .sizeMismatch, .incorrectPassword: return false
            default: throw error.named(storage.entries.first { $0.folder == (proof?.folder ?? firstDecodable) }?.path ?? "", encrypted: false)
            }
        }
    }

    /// The largest file ``checkPassword()`` decodes to prove the password.
    static let passwordProofLimit = 4 << 20

    /// Whether the password is known to be right: the header decrypted and matched its CRC (an encrypted header), or
    /// ``checkPassword()`` decoded a file that matched its CRC. While it's `false`, a failure in an encrypted folder
    /// is reported as ``SevenZipError/incorrectPassword(_:)`` (a wrong password, or damage); once it's `true`, as the
    /// damage it is (``SevenZipError/decoding(_:_:)``, ``SevenZipError/crcMismatch(_:expected:actual:)``,
    /// ``SevenZipError/sizeMismatch(_:expected:actual:)``). Extraction and ``verify(password:)`` with another
    /// password than the archive's start unverified.
    public var isPasswordVerified: Bool { storage.isPasswordVerified }

    /// How many runs each folder can be decoded in at once (1: only from its start), for tests.
    package func independentRunCounts() -> [Int] {
        storage.database.folders.map { folder in
            guard !folder.coders.isEmpty else { return 1 }
            return ExtractionLayout.independentRuns(folder, in: storage, size: folder.unpackSize(in: storage.database), minimumSegment: 1)?.runs.count ?? 1
        }
    }

    /// How many runs feed each folder's last coder (0: not decoded so), for tests.
    package func stagedRunCounts() -> [Int] {
        storage.database.folders.map { folder in
            guard !folder.coders.isEmpty else { return 0 }
            return ExtractionLayout.stagedRuns(folder, in: storage, end: folder.unpackSize(in: storage.database), minimumSegment: 1)?.runs.count ?? 0
        }
    }

    /// How many 7zAES keys this archive and its copies derived (for tests): one per salt and password.
    package var keyDerivations: Int { storage.keys.derivations }

    /// Ends this copy's use of the archive: the decoders it keeps go. (The mapping goes with the last copy.)
    public func close() {}

    /// The data of `entry` (a file's contents, a link's target), checked against its CRC.
    ///
    /// Decodes the entry's folder from its start up to the entry: in a solid folder, every entry before it too. For
    /// many entries, extraction decodes each folder once.
    ///
    /// - Throws: As extraction does for the entry's data.
    public func contents(of entry: SevenZipEntry) throws(SevenZipError) -> [UInt8] {
        guard entry.hasData else { return [] }
        let folder = storage.database.folders[entry.folder]
        do throws(SevenZipError) {
            let decoder = FolderDecoder(archive: storage)
            let stream = try decoder.start(entry.folder)
            // Skip the entries before it.
            var skipped = 0
            let scratch = RawStorage(byteCount: 1 << 16)
            while skipped < entry.folderOffset {
                let count = min(scratch.byteCount, entry.folderOffset - skipped)
                let read = try unsafe scratch.withOutputRawSpan(overwriting: 0..<count) { output throws(SevenZipError) -> Int in
                    try stream.fill(&output)
                    return output.byteCount
                }
                guard read == count else { throw .decoding(.insufficientData, "") }
                skipped += count
            }
            var bytes: [UInt8] = []
            let size = Int(entry.size)
            bytes.reserveCapacity(min(size, 64 << 20))
            while bytes.count < size {
                let chunk = min(size - bytes.count, 1 << 20)
                let before = bytes.count
                try bytes.append(writingUpTo: chunk) { (output: inout OutputRawSpan) throws(SevenZipError) in
                    try stream.fill(&output)
                }
                guard bytes.count - before == chunk else { throw .decoding(.insufficientData, "") }
            }
            if let crc = entry.crc {
                let actual = CRC32.checksum(bytes.span.bytes)
                guard actual == crc else { throw .crcMismatch("", expected: crc, actual: actual) }
            }
            return bytes
        } catch {
            throw error.named(entry.path, encrypted: storage.blamesPassword(folder.isEncrypted))
        }
    }

    /// A symbolic link's target, its data as UTF-8.
    ///
    /// - Throws: As ``contents(of:)`` does; ``SevenZipError/unsupportedFeature(_:)`` for a target of 4 × `PATH_MAX`
    ///   bytes or more (no link can hold it).
    public func linkTarget(of entry: SevenZipEntry) throws(SevenZipError) -> String {
        guard !Self.isOversizedLink(entry) else { throw .unsupportedFeature("a symbolic link target of \(entry.size) bytes") }
        return try String(decoding: contents(of: entry), as: UTF8.self)
    }
}

/// What every copy of an archive shares: the mapping, the parsed header, the password, and the keys derived from it.
final class ArchiveStorage: Sendable {
    /// The archive's bytes: one file's, or a set of volumes' end to end. Every offset is in the whole.
    let parts: MappedParts
    /// Where the archive ends: its header does.
    let end: Int
    let database: Database
    let catalog: Catalog
    var entries: SevenZipEntries { SevenZipEntries(catalog: catalog) }
    /// The password as 7zAES hashes it (UTF-16LE), cleared when the archive's last copy goes.
    let password: SecretBytes?
    let keys: KeyCache
    let headerEncrypted: Bool
    /// Whether `password` is known to be right (an encrypted header decoded, or a file decoded by `checkPassword()`).
    private let passwordVerified: Atomic<Bool>

    init(
        parts: MappedParts, end: Int, database: Database, catalog: Catalog, password: SecretBytes?, keys: KeyCache, headerEncrypted: Bool,
        passwordVerified: Bool = false
    ) {
        self.parts = parts
        self.end = end
        self.database = database
        self.catalog = catalog
        self.password = password
        self.keys = keys
        self.headerEncrypted = headerEncrypted
        self.passwordVerified = Atomic(passwordVerified)
        // The largest LZMA or LZMA2 output of a folder a writer decodes whole (up to `ExtractionLayout.decodedLimit`):
        // larger folders are segmented, and a hint past them would give every writer's decoder a large window.
        var hint = 0
        for folder in database.folders where folder.unpackSize(in: database) <= ExtractionLayout.decodedLimit {
            for position in 0..<folder.coders.count {
                let method = database.coders[folder.coders.lowerBound + position].method
                guard method == Coder.Method.lzma || method == Coder.Method.lzma2 else { continue }
                hint = max(hint, database.unpackSizes[folder.unpackSizes.lowerBound + position])
            }
        }
        // Capped: a coder inside a small folder can claim any output size (a hostile header's), and the window isn't
        // charged to `decoderMemory`.
        lzmaWindowHint = min(hint, ExtractionLayout.decodedLimit)
    }

    /// The window LZMA and LZMA2 decoders start with (`Decompressor.minimumWindowSize`, capped by each stream's
    /// dictionary): a decoder reused across folders allocates it once rather than growing it folder by folder.
    let lzmaWindowHint: Int

    var isPasswordVerified: Bool { passwordVerified.load(ordering: .relaxed) }

    func verifyPassword() {
        passwordVerified.store(true, ordering: .relaxed)
    }

    /// Whether a failure to decode a folder (`encrypted` or not) may be the password's: an encrypted one's while the
    /// password isn't verified. What `SevenZipError.named(_:encrypted:)` is given.
    func blamesPassword(_ encrypted: Bool) -> Bool {
        encrypted && !isPasswordVerified
    }

    /// The largest encoded header decoded: 1 GiB (a header for a million files is about 30 MB).
    static let maximumHeaderSize = 1 << 30

    /// Reads the archive's header.
    static func open(_ parts: MappedParts, password: SecretBytes?) throws(SevenZipError) -> ArchiveStorage {
        var scratch: RawStorage?
        let signature = try parts.withBytes(0..<min(SignatureHeader.size, parts.count), scratch: &scratch) { bytes throws(SevenZipError) in
            try SignatureHeader.parse(bytes)
        }
        let keys = KeyCache()
        if signature.nextHeaderSize == 0 {
            guard signature.nextHeaderOffset == 0, signature.nextHeaderCRC == 0 else { throw .invalidHeader("start header") }
            return ArchiveStorage(
                parts: parts, end: SignatureHeader.size, database: Database(), catalog: Catalog(), password: password, keys: keys, headerEncrypted: false
            )
        }
        guard signature.nextHeaderOffset < 1 << 62, signature.nextHeaderSize <= 1 << 48 else { throw .invalidHeader("start header") }
        let start = SignatureHeader.size + Int(signature.nextHeaderOffset)
        let (end, overflow) = start.addingReportingOverflow(Int(signature.nextHeaderSize))
        guard !overflow, end <= parts.count else { throw .truncated("the header") }
        // In place, or a copy when volumes cut it (as large as the header, which they hold).
        let (file, offset) = try rethrowing(as: { SevenZipError($0) }) { () throws(DiskError) in try parts.mapped(start..<end) }
        let header = file.bytes.extracting(offset..<(offset + end - start))
        guard CRC32.checksum(header) == signature.nextHeaderCRC else { throw .invalidHeader("header (its CRC doesn't match)") }

        var parser = HeaderParser(
            header, in: file.bytes, rootOffset: start - offset, isDecoded: false, dataStart: SignatureHeader.size, dataEnd: start
        )
        let type = try parser.number()
        if type == PropertyID.header {
            let (database, catalog) = try parser.header()
            return ArchiveStorage(parts: parts, end: end, database: database, catalog: catalog, password: password, keys: keys, headerEncrypted: false)
        }
        guard type == PropertyID.encodedHeader else { throw parser.malformed }
        var encoded = Database()
        let ranges = try parser.streamsInfo(into: &encoded)
        guard ranges.folders.count <= 1 else { throw parser.malformed }
        guard let folder = encoded.folders.first else {
            return ArchiveStorage(parts: parts, end: end, database: Database(), catalog: Catalog(), password: password, keys: keys, headerEncrypted: false)
        }
        let decoded = try decodeHeader(folder, encoded: encoded, parts: parts, password: password, keys: keys)
        var inner = HeaderParser(decoded.span.bytes, in: decoded.span.bytes, isDecoded: true, dataStart: SignatureHeader.size, dataEnd: start)
        guard try inner.number() == PropertyID.header else { throw inner.malformed }
        let (database, catalog) = try inner.header()
        // An encrypted header that decoded and matched its CRC proves the password (7-Zip uses one for everything).
        return ArchiveStorage(
            parts: parts, end: end, database: database, catalog: catalog, password: password, keys: keys, headerEncrypted: folder.isEncrypted,
            passwordVerified: folder.isEncrypted
        )
    }

    /// Decodes an encoded header's folder: whole, checked against its CRC. A failure in an encrypted header is a
    /// wrong password (or damage: 7-Zip can't tell them apart).
    private static func decodeHeader(
        _ folder: Folder, encoded: Database, parts: MappedParts, password: SecretBytes?, keys: KeyCache
    ) throws(SevenZipError) -> [UInt8] {
        if folder.isEncrypted, password == nil { throw .passwordRequired("header") }
        let size = folder.unpackSize(in: encoded)
        // A folder has a packed stream (the parser refuses one without), so there are pack offsets: checked anyway.
        guard let first = encoded.packOffsets.first, let last = encoded.packOffsets.last else { throw .invalidHeader("encoded header") }
        let packed = last - first
        // Believed only as far as the packed bytes can expand (LZMA's longest matches: about 8,000 to 1).
        guard size <= maximumHeaderSize, size <= max(1 << 20, packed.multipliedReportingOverflow(by: 8192).partialValue) else {
            throw .invalidHeader("encoded header (its size)")
        }
        let storage = ArchiveStorage(parts: parts, end: parts.count, database: encoded, catalog: Catalog(), password: password, keys: keys, headerEncrypted: false)
        let decoder = FolderDecoder(archive: storage)
        var bytes: [UInt8] = []
        // All of it at once: memory that isn't written to costs nothing, and growing kept the last copy beside the next.
        bytes.reserveCapacity(size)
        do throws(SevenZipError) {
            let stream = try decoder.start(0)
            while bytes.count < size {
                let chunk = min(size - bytes.count, 1 << 20)
                let before = bytes.count
                try bytes.append(writingUpTo: chunk) { (output: inout OutputRawSpan) throws(SevenZipError) in
                    try stream.fill(&output)
                }
                guard bytes.count - before == chunk else { throw .decoding(.insufficientData, "") }
            }
            if let crc = folder.crc, CRC32.checksum(bytes.span.bytes) != crc {
                throw .crcMismatch("header", expected: crc, actual: 0)
            }
        } catch {
            switch error {
            case .unsupportedMethod, .unsupportedFeature, .passwordRequired: throw error.named("header", encrypted: false)
            default: throw folder.isEncrypted ? .incorrectPassword("header") : .invalidHeader("encoded header (\(error))")
            }
        }
        return bytes
    }
}
