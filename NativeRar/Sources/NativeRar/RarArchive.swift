internal import Bytes
public import Disk
internal import Synchronization

/// A RAR archive, opened: every volume found and mapped, its headers read, its entries listed. Read with
/// ``extract(into:options:observer:)``, ``verify(password:)``, ``contents(of:maximumDictionarySize:)``, and
/// ``readContents(at:range:verifies:maximumDictionarySize:begin:piece:end:)``.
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
/// Encryption: RAR5's AES-256, RAR 2.9–4.x's AES-128, and RAR 2.0's, 1.5's, and 1.3's ciphers, for data and headers.
/// An archive whose headers are encrypted throws ``RarError/passwordRequired(_:)`` (`"headers"`) without a password
/// and ``RarError/passwordIncorrect(_:)`` with a wrong one; encrypted files list (``needsPassword``) and fail the same
/// way when read (RAR 1.5–4.x's wrong password as a checksum mismatch: nothing tells it apart before).
public struct RarArchive: Sendable {
    /// The archive's path, as given (a later volume's, if that's what was opened).
    public let path: FilePath
    let storage: ArchiveStorage

    /// Whether `bytes` start with a RAR signature: RAR5's (`Rar!\x1A\x07\x01\x00`), RAR 1.5–4.x's
    /// (`Rar!\x1A\x07\x00`), or RAR 1.4's (`RE~^`). Self-extracting archives start with their stub instead: opening
    /// one finds the signature past it.
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        switch Signature.format(at: 0, in: bytes, count: bytes.byteCount) {
        case .rar50?: bytes.byteCount >= Signature.rar5Size && bytes.byte(at: 7) == 0
        case .rar15?, .rar14?: true
        default: false
        }
    }

    /// Whether the program `bytes` is a self-extracting RAR archive: a Windows program with the signature where its
    /// sections end, or another (MS-DOS's, Linux's) with the signature where ``init(path:password:)`` finds it and
    /// headers that read after it.
    public static func isSelfExtractor(_ bytes: RawSpan) -> Bool {
        if let program = PortableExecutable(bytes) {
            return program.overlayStart.map { hasMagic(bytes.extracting($0...)) } ?? false
        }
        return (try? HeaderParser.volume(bytes, index: 0)) != nil
    }

    /// Where an entry named `name` is extracted, relative to the destination: unrar's `ConvertPath` (past the last
    /// `/../`, a `//server/share/` prefix, leading `.`s and `/`s), then cleaned as Disk cleans names; `nil` when nothing
    /// is left. For callers that must know an archive's paths before extracting it (archives extracted together into one
    /// directory).
    public static func destinationPath(of name: RawSpan) -> [UInt8]? {
        RarPaths.destination(name)
    }

    /// The volume set a file's name says it belongs to, without opening it, as unrar names volumes: new numbering's
    /// `name.partN.rar` (`backup.part03.rar`: first volume `backup.part01.rar`, set `backup`), old numbering's
    /// `name.rar` and `name.r00` … `name.z99` (`backup.r07`: first volume `backup.rar`). A plain `name.rar` is its own
    /// first volume. Volumes of one set give the same first volume: use it to recognize them.
    ///
    /// - Parameter fileName: A file's name (its last path component).
    /// - Returns: The set's first volume's name and the set's name, or `nil` if the name isn't a RAR volume's.
    public static func volumeSet(ofFileNamed fileName: String) -> RarVolumeSetName? {
        guard let set = VolumeNames.set(of: Array(fileName.utf8)) else { return nil }
        let name = String(decoding: set.name, as: UTF8.self)
        return RarVolumeSetName(firstVolume: String(decoding: set.first, as: UTF8.self), name: name, isNewNumbering: set.isNew)
    }

    /// Opens the archive at `path`: maps it and every other volume of its set, and reads their headers.
    ///
    /// - Parameters:
    ///   - path: The archive, or any volume of a multi-volume set.
    ///   - password: For encrypted headers and data; `nil` if there's none.
    /// - Throws: ``RarError/disk(_:)`` if a volume can't be opened; ``RarError/notARarArchive``;
    ///   ``RarError/unsupportedVersion(_:)`` for RAR 1.4–4.x; ``RarError/truncated(_:)`` and
    ///   ``RarError/invalidHeader(_:)`` for damaged headers; ``RarError/missingVolume(_:)`` and
    ///   ``RarError/wrongVolume(_:)``; ``RarError/passwordRequired(_:)`` for encrypted headers without a password,
    ///   ``RarError/passwordIncorrect(_:)`` with the wrong one.
    public init(path: FilePath, password: String? = nil) throws(RarError) {
        // An empty password is none, as in unrar.
        let password = RarPassword(password)
        // Keys derived for the headers are kept for the data (archives usually share one salt).
        let keyCache = KeyCache()
        let volumes = try VolumeSet.volumes(from: path, keys: HeaderKeys(password: password, cache: keyCache))
        if volumes[0].headers.headerEncryption != nil, volumes[0].shadow == nil { throw .passwordRequired("headers") }
        self.path = path
        storage = try ArchiveStorage(volumes: volumes, password: password, keyCache: keyCache)
        // Headers decrypted to their CRCs prove the password.
        if volumes[0].shadow != nil { storage.verifyPassword() }
    }

    /// Opens the archive in `file`, mapped by the caller and named `path`: one volume, for an archive that was cut into
    /// parts without looking (`NAME.rar.001`) and joined. RAR's own volumes are found by ``init(path:password:)``.
    ///
    /// - Throws: As ``init(path:password:)``; ``RarError/missingVolume(_:)`` for a volume of a set.
    public init(file: MappedFile, path: FilePath, password: String? = nil) throws(RarError) {
        let password = RarPassword(password)
        let keyCache = KeyCache()
        let volume = try VolumeSet.open(file, path: path, index: 0, keys: HeaderKeys(password: password, cache: keyCache))
        if volume.headers.headerEncryption != nil, volume.shadow == nil { throw .passwordRequired("headers") }
        guard volume.headers.main.volumeNumber == 0, !VolumeSet.continues(volume) else { throw .missingVolume(path.string) }
        self.path = path
        storage = try ArchiveStorage(volumes: [volume], password: password, keyCache: keyCache)
        if volume.shadow != nil { storage.verifyPassword() }
    }

    /// What's wrong with the archive itself, known once it's open, though its entries may all be whole: a RAR5 volume
    /// without its end block (``RarError/missingEndBlock(_:)``: it may be cut short, and what followed isn't listed), a
    /// volume with damaged blocks other than file headers, and entries whose own headers are damaged (both
    /// ``RarError/invalidHeader(_:)``). ``extract(into:options:observer:)`` and ``verify(options:)`` don't report them.
    /// (A RAR 1.5–4.x volume without an end block is common, and isn't one.)
    public var problems: [RarError] { storage.problems }

    /// Every entry, in the archive's order (a file split across volumes is one entry; service headers aren't entries).
    public var entries: RarEntries { RarEntries(catalog: storage.catalog) }

    /// The volumes' paths, the first first (one for an archive that isn't a volume set).
    public var volumePaths: [FilePath] { storage.volumes.map(\.path) }

    /// Whether the archive ends with a header that says so: its last volume does. RAR 2.x and older wrote none.
    public var isEndMarked: Bool { storage.end == .marked }

    /// Whether the header an archive of its format ends with isn't there: the last file read was cut short, or more should
    /// follow it. RAR5 always writes one; an older set's volumes all have one or none does.
    public var isEndMissing: Bool { storage.end == .missing }

    /// How many headers that don't match their checksums were read, or read past, as unrar does, in RAR 4.x and older: files'
    /// (their entries say so), and others, each of which may have been a file's.
    public var damagedHeaderCount: Int { storage.damagedBlocks }

    /// Whether the main header says the archive is solid (files compressed as one stream; each file says it too).
    public var isSolid: Bool { storage.isSolid }

    /// Whether the main header says the archive is locked (it can't be changed by RAR).
    public var isLocked: Bool { storage.isLocked }

    /// Whether any entry's data is encrypted.
    public var hasEncryptedData: Bool { storage.catalog.records.contains { $0.flags.contains(.encrypted) } }

    /// Whether reading needs a password the archive wasn't opened with: some data is encrypted and there's none.
    public var needsPassword: Bool { hasEncryptedData && storage.password == nil }

    /// Whether the password the archive was opened with is proven: by RAR5's check value, by encrypted headers that
    /// decrypted, or by an encrypted file whose checksum matched (``checkPassword()`` or reading). Until it is, an
    /// encrypted file's failing data is reported as ``RarError/passwordIncorrect(_:)``; after, as damage.
    public var isPasswordVerified: Bool { storage.isPasswordVerified }

    /// Whether the password the archive was opened with is its encrypted files', as Native7z's `checkPassword()`
    /// answers: RAR5's check value on the first encrypted file that has one; otherwise the smallest encrypted file (at
    /// most ``passwordProofLimit``) that starts its own stream, decoded and checksummed here. `true` is proof
    /// (``isPasswordVerified`` becomes `true`); `false` means that file didn't decrypt (a wrong password, or damage);
    /// `nil` when nothing could tell (no password, nothing encrypted, no such file, or it can't be decoded).
    public func checkPassword() -> Bool? {
        let catalog = storage.catalog
        guard storage.password != nil else { return nil }
        if storage.isPasswordVerified { return true }
        let encrypted = catalog.records.indices.filter { catalog.records[$0].flags.contains(.encrypted) }
        if let index = encrypted.first(where: { catalog.encryption(catalog.records[$0])?.passwordCheck != nil }) {
            return storage.encryptionFailure(index, named: "") == nil
        }
        var proof: (index: Int, size: UInt64)?
        for index in encrypted where storage.streamStart(of: index) == index && storage.failure(of: index) == nil {
            guard let size = catalog.size(index), size > 0, size <= Self.passwordProofLimit, size < proof?.size ?? .max else { continue }
            proof = (index, size)
        }
        guard let proof else { return nil }
        do throws(RarError) {
            _ = try storage.readEntry(proof.index, limit: Int(Self.passwordProofLimit) + ExtractionLayout.overrunPerFile)
            return true
        } catch .passwordIncorrect {
            return false
        } catch {
            return nil
        }
    }

    /// The largest file ``checkPassword()`` decodes to prove the password.
    static let passwordProofLimit: UInt64 = 1 << 20

    /// How many keys the archive's password has been derived into (for tests: once per salt).
    package var keyDerivations: Int { storage.keyCache.derivations }

    /// The PPMd model entry `index`'s data starts by asking for, or 0: what its stream's decoder memory adds to the
    /// window (for tests).
    package func ppmdModel(_ index: Int) -> Int { storage.ppmdModel(index) }

    /// The memory the open archive asks for its entries: the catalog's arrays (`Catalog.footprint`: what it reserved)
    /// and the streams' map, made at its size (for tests).
    package var catalogBytes: Int {
        storage.catalog.footprint + storage.streamStarts.count * MemoryLayout<Int>.stride
    }

    /// Ends this copy's use of the archive. (The mappings go with the last copy.)
    public func close() {}

    /// The archive comment, if there is one (a `CMT` service header, decoded and checked against its checksum).
    ///
    /// - Throws: As ``contents(of:)`` does for the comment's data.
    public func comment() throws(RarError) -> String? {
        if let old = storage.catalog.oldComment {
            // unrar shows it as text (UTF-8 here, else code page 437, as names).
            var text: [UInt8] = []
            Catalog.appendCommentText(old.span.bytes, into: &text)
            return String(decoding: text, as: UTF8.self)
        }
        // TODO: phase 2: a packed old comment (RAR 1.4's under the Cmt13 cipher, RAR 1.5–2.x's with versions 15–29, its
        // CRC CRC-32's low 16 bits) and a RAR 1.5–4.x `CMT` service header that isn't stored need `RAR4Decoder`: until
        // then they read as no comment.
        if storage.catalog.packedOldComment { return nil }
        guard let comment = storage.catalog.comment else { return nil }
        if Catalog.rar4Version(comment) != nil, Catalog.dictionary(comment).unsupported != nil { return nil }
        // unrar's `MAXCMTSIZE`: a larger comment isn't read.
        guard let size = storage.catalog.size(comment), size <= 0x40000 else { return nil }
        let single = ArchiveStorage(single: comment, of: storage)
        // What the decoder writes past the size is checked but not shown: unrar reads a comment into a buffer of its size.
        let bytes = try Array(single.readEntry(0, limit: 0x40000 + Overrun.maximumKept).prefix(Int(size)))
        // unrar shows it up to a Ctrl-Z, and as UTF-8.
        let end = bytes.firstIndex(of: 0x1A) ?? bytes.count
        return String(validUTF8PrefixOf: bytes.span.bytes.extracting(0..<end))
    }

    /// The data of `entry` (a file's contents, or a file copy's: its source's), checked against its checksum.
    ///
    /// Decodes the entry's solid stream from its start up to the entry: in a solid archive, every file before it too.
    /// For many entries, extraction decodes each stream once.
    ///
    /// - Parameters:
    ///   - entry: The entry.
    ///   - maximumDictionarySize: The largest dictionary its stream may need (as
    ///     ``RarExtractionOptions/maximumDictionarySize``, 4 GiB by default).
    /// - Throws: As extraction does for the entry's data (``RarError/dictionaryTooLarge(_:_:)`` past
    ///   `maximumDictionarySize`); ``RarError/unsupportedFeature(_:)`` for a file over 4 GiB.
    public func contents(of entry: RarEntry, maximumDictionarySize: UInt64 = 4 << 30) throws(RarError) -> [UInt8] {
        guard entry.index < storage.catalog.count else { return [] }
        var index = entry.index
        if entry.kind == .fileCopy {
            // The last file before it at its target's path (as extraction copies it).
            guard let source = storage.copySource(of: index) else { throw .missingLinkSource(entry.path, entry.linkTarget ?? "") }
            index = source
        }
        guard storage.catalog.kind(index) == .file else { return [] }
        return try storage.readEntry(index, limit: 1 << 32, maximumDictionarySize: maximumDictionarySize)
    }
}

/// What every copy of an archive shares: the volumes' mappings, the catalog, and the password.
@safe
final class ArchiveStorage: Sendable {
    /// A volume's path, and its mapping's bytes, which live as long as `files` (and `self`): one array for both.
    @safe
    struct Volume: @unchecked Sendable {
        let path: FilePath
        // Unsafe: an address. Safe: read-only memory `files` keeps mapped.
        let bytes: UnsafeRawBufferPointer
    }

    let volumes: [Volume]
    /// The volumes' mappings, apart from their paths: read per slice of packed data by every worker, so each read
    /// touches no reference count (copying a `Volume` retained its file and path, objects all 24 workers shared:
    /// howfar's parallel verification spent a third of its time in contended `swift_retain`).
    let files: [MappedFile]
    let catalog: Catalog
    /// Made once from the password given, and cleared when the last who has it goes.
    let password: RarPassword?
    let isSolid: Bool
    let isLocked: Bool
    /// Whether the last volume ends as its format's do.
    let end: End
    /// How many headers don't match their checksums.
    let damagedBlocks: Int
    enum End { case marked, missing, unmarked }
    /// For each entry, the first entry of its decoding stream (itself for a stored file, a directory, or a file that
    /// starts a stream). Empty when every entry starts its own (``streamStart(of:)``): an archive that isn't solid.
    let streamStarts: [Int]
    /// The password's keys, by salt.
    let keyCache: KeyCache
    /// ``RarArchive/problems``, found as the archive was opened.
    let problems: [RarError]
    /// Whether the password is proven (``isPasswordVerified``): set once, by any copy reading this storage.
    let passwordVerified = Atomic<Bool>(false)

    init(volumes: [OpenedVolume], password: RarPassword?, keyCache: KeyCache = KeyCache()) throws(RarError) {
        files = volumes.map(\.file)
        // Unsafe: the mappings' addresses. Safe: each lives as long as its file, which `files` keeps.
        self.volumes = volumes.map { unsafe Volume(path: $0.path, bytes: $0.file.buffer(0..<$0.file.count)) }
        catalog = try Catalog(volumes, keys: HeaderKeys(password: password, cache: keyCache))
        self.password = password
        isSolid = volumes[0].headers.main.isSolid
        isLocked = volumes[0].headers.main.isLocked
        damagedBlocks = volumes.reduce(0) { $0 + $1.headers.damagedBlocks } + catalog.records.count { $0.flags.contains(.headerDamaged) }
        end = volumes[volumes.count - 1].headers.hasEnd ? .marked
            : volumes[0].headers.format == .rar50 || volumes.contains { $0.headers.hasEnd } ? .missing : .unmarked
        streamStarts = Self.streams(catalog)
        problems = Self.problems(volumes, catalog)
        self.keyCache = keyCache
    }

    /// ``RarArchive/problems`` of the volumes' headers and the catalog. Allocates only when there's one.
    private static func problems(_ volumes: [OpenedVolume], _ catalog: Catalog) -> [RarError] {
        var problems: [RarError] = []
        for volume in volumes {
            let headers = volume.headers
            if headers.format == .rar50, !headers.hasEnd { problems.append(.missingEndBlock(volume.path.string)) }
            if headers.damagedBlocks > 0 {
                problems.append(.invalidHeader("block in '\(volume.path.lastComponent?.string ?? volume.path.string)' (its CRC doesn't match)"))
            }
        }
        for index in catalog.records.indices where catalog.records[index].flags.contains(.headerDamaged) {
            problems.append(.invalidHeader("header of '\(catalog.entry(index).path)' (its CRC doesn't match)"))
        }
        return problems
    }

    /// Which compressed files continue the stream of the one before: a compressed file with the solid flag continues
    /// the last compressed file's stream (stored files, directories, and links don't touch it); any other starts one.
    /// Empty when none continues another's.
    static func streams(_ catalog: Catalog) -> [Int] {
        var starts: [Int] = []
        var current = -1
        for index in 0..<catalog.count where isCompressed(catalog, index) {
            if catalog.records[index].compression & 0x40 != 0, current >= 0 {
                // The first that continues a stream: the array is made, every entry its own start until set.
                if starts.isEmpty { starts = Array(0..<catalog.count) }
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

    func streamStart(of index: Int) -> Int { streamStarts.isEmpty ? index : streamStarts[index] }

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

    /// The entry a hard link or file copy at `index` names: the last entry before it at its target's path (a file, a
    /// hard link, or a copy), not followed further; or `nil`.
    func linkedEntry(of index: Int) -> Int? {
        entriesByPath.withLock { entries in
            let built = entries ?? Self.entriesByPath(catalog)
            entries = built
            return Self.resolve(index, in: built, catalog, followsLinks: false)
        }
    }

    /// Follows `index`'s target back to a file (or, with `followsLinks` off, to the entry it names): each step goes to
    /// an earlier entry, so it ends.
    private static func resolve(_ index: Int, in entries: [[UInt8]: [Int]], _ catalog: Catalog, followsLinks: Bool = true) -> Int? {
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
            if !followsLinks { return at }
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
        // Unsafe: a span over the mapping's address. Safe: the mapping lives as long as `self` (its `files`), which the
        // caller holds through `body`; every piece's range was checked against its volume's size when its header was
        // read. (Through the address, not `files[volume].bytes`: no reference count touched, see `files`.)
        let bytes = unsafe volumes[volume].bytes
        let span = unsafe RawSpan(_unsafeBytes: bytes)
        return try body(span.extracting(range))
    }

    /// The checksum piece `index`'s volume recorded for its packed bytes, ready to run over them as they pass (`.none`
    /// when there's none: the last part of a split file, whose data's own checksum covers it).
    func pieceChecksum(_ index: Int) -> PieceChecksum {
        let piece = catalog.pieces[index]
        guard piece.check >= 0 else { return .none }
        return PieceChecksum(catalog.checks[Int(piece.check)])
    }

    /// Why `index`'s data can't be read before anything is decoded (encryption, an unsupported compression, a stream
    /// that one of those breaks), or `nil`.
    func failure(of index: Int) -> RarError? {
        if let error = ownFailure(index, named: false) { return error }
        // A solid file after one that can't be decoded can't be either.
        let start = streamStart(of: index)
        if start != index {
            for earlier in start..<index where isInStream(earlier) && streamStart(of: earlier) == start {
                if let error = ownFailure(earlier, named: true) { return failure(after: earlier, error) }
            }
        }
        return nil
    }

    /// What a later file of a solid stream fails with when the stream broke at `cause` with `error` (the cause's own,
    /// before naming): that it can't be decoded because of `cause`, not `cause`'s reason under its own name. A password
    /// failure stays one (the stream's files share the password: an app asks for it from any of them), and
    /// cancellation stays cancellation. Verification, extraction, and `contents(of:)` all report later files with it.
    func failure(after cause: Int, _ error: RarError) -> RarError {
        if error.isCancellation { return error }
        let blamed = blamingPassword(error.named(catalog.path(cause)), index: cause)
        return blamed.isPasswordFailure ? blamed : .precedingFailure("", catalog.path(cause))
    }

    /// Why `index`'s own data can't be read before anything is decoded (its encryption, an unsupported compression),
    /// named when `named`, or `nil`: ``failure(of:)`` without the stream's earlier files.
    func ownFailure(_ index: Int, named: Bool) -> RarError? {
        let record = catalog.records[index]
        let name = named ? catalog.path(index) : ""
        if let error = encryptionFailure(index, named: name) { return error }
        if let unsupported = Catalog.dictionary(record).unsupported { return .unsupportedMethod(unsupported, name) }
        return nil
    }

    /// Entry `index`'s data whole (a file for `contents(of:)`, the comment), at most `limit` bytes: its stream decoded
    /// from its start, its dictionary at most `maximumDictionarySize`.
    func readEntry(_ index: Int, limit: Int, maximumDictionarySize: UInt64 = 4 << 30) throws(RarError) -> [UInt8] {
        let path = catalog.path(index)
        if let error = failure(of: index) { throw error.named(path) }
        var reader = DataReader(archive: self, maximumDictionarySize: maximumDictionarySize)
        do throws(RarError) {
            let stream = streamStart(of: index)
            if isInStream(index), stream != index {
                // The stream's files before it, read past.
                for earlier in stream..<index where isInStream(earlier) && streamStart(of: earlier) == stream {
                    do throws(RarError) {
                        try reader.start(earlier, continuing: earlier != stream)
                        try reader.drain()
                    } catch {
                        throw failure(after: earlier, error)
                    }
                }
            }
            try reader.start(index, continuing: isInStream(index) && index != stream)
            let expected = catalog.size(index).map { Int(clamping: $0) }
            guard expected ?? 0 <= limit else { throw .unsupportedFeature("a file of \(expected ?? 0) bytes read whole") }
            var bytes: [UInt8] = []
            // Room for what the header claims, up to what its packed data could plausibly hold: grown as it comes.
            bytes.reserveCapacity(min(expected ?? 0, 1 << 20))
            var checksum = self.checksum(index)
            defer { checksum.wipe() }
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
            try checksum.check(overrun: reader.overrun)
            checked(index)
            // What the decoder wrote past the size, which the checksum covers: unrar's `p` gives it too.
            if reader.overrun.count > 0 {
                guard bytes.count + reader.overrun.count <= limit else {
                    throw .unsupportedFeature("a file of more than \(limit) bytes read whole")
                }
                bytes.append(contentsOf: reader.overrun.bytes)
            }
            return bytes
        } catch {
            throw blamingPassword(error.named(path), index: index)
        }
    }

    /// `other` with another password.
    fileprivate init(sharing other: ArchiveStorage, password: RarPassword) {
        volumes = other.volumes
        files = other.files
        catalog = other.catalog
        self.password = password
        isSolid = other.isSolid
        isLocked = other.isLocked
        end = other.end
        damagedBlocks = other.damagedBlocks
        streamStarts = other.streamStarts
        problems = other.problems
        keyCache = KeyCache()
    }

    /// A storage for one record of `other`'s volumes (the comment's data, read as a file).
    init(single record: EntryRecord, of other: ArchiveStorage) {
        volumes = other.volumes
        files = other.files
        catalog = Catalog(single: record, of: other.catalog)
        password = other.password
        isSolid = false
        isLocked = other.isLocked
        end = other.end
        damagedBlocks = 0
        streamStarts = []
        problems = []
        keyCache = other.keyCache
    }
}

extension ArchiveStorage {
    /// This storage, or one sharing its volumes and catalog with `password` instead (when given and different).
    func with(password other: String?) -> ArchiveStorage {
        guard let other = RarPassword(other), other != password else { return self }
        return ArchiveStorage(sharing: self, password: other)
    }
}

/// A volume set as a file's name shows it (``RarArchive/volumeSet(ofFileNamed:)``).
public struct RarVolumeSetName: Sendable, Hashable {
    /// The set's first volume's name: `backup.part01.rar`, `backup.rar`.
    public let firstVolume: String
    /// The set's name: its first volume's less the volume number and extension (`backup`).
    public let name: String
    /// Whether the name is new numbering's (`name.partN.rar`) rather than old's (`name.rar`, `name.r00`, …): sets of
    /// both kinds can share a name.
    public let isNewNumbering: Bool
}

/// The files of each decoding stream (a stored file or a link is a stream of its own), streams in the order of their
/// first files: a counting sort over ``ArchiveStorage/streamStart(of:)``, a few allocations whatever the number of
/// streams (not an array per stream: a multi-volume set of 6,714 one-file streams made 6,714 of them).
struct StreamGroups {
    /// Stream `k`'s files are `files[offsets[k]..<offsets[k + 1]]`.
    private let offsets: [Int]
    private let files: [Int]

    var count: Int { offsets.count - 1 }

    /// Stream `stream`'s files, in archive order.
    func files(_ stream: Int) -> ArraySlice<Int> { files[offsets[stream]..<offsets[stream + 1]] }

    init(_ archive: ArchiveStorage) {
        let catalog = archive.catalog
        // Each stream's number, at its first file.
        var number = [Int32](repeating: -1, count: catalog.count)
        var streams = 0, fileCount = 0
        for index in 0..<catalog.count where catalog.kind(index) == .file {
            fileCount += 1
            if archive.streamStart(of: index) == index {
                number[index] = Int32(truncatingIfNeeded: streams)
                streams += 1
            }
        }
        // Each stream's file count at `offsets[k + 1]`, then summed: where each stream's files start.
        var offsets = [Int](repeating: 0, count: streams + 1)
        for index in 0..<catalog.count where catalog.kind(index) == .file {
            offsets[Int(number[archive.streamStart(of: index)]) + 1] += 1
        }
        for stream in 0..<streams {
            offsets[stream + 1] += offsets[stream]
        }
        // Placed in archive order: `next[k]` is where stream `k`'s next file goes.
        var files = [Int](repeating: 0, count: fileCount)
        var next = offsets
        for index in 0..<catalog.count where catalog.kind(index) == .file {
            let stream = Int(number[archive.streamStart(of: index)])
            files[next[stream]] = index
            next[stream] += 1
        }
        self.offsets = offsets
        self.files = files
    }
}

/// One decoding stream's files, in archive order, read from the catalog as they're asked for (no array): the entry that
/// starts the stream, and for a compressed one the solid files after it that continue it, past anything between them.
struct StreamFiles: Sequence {
    private let archive: ArchiveStorage
    /// The stream's first file.
    let first: Int
    /// Past the stream's last file.
    private let end: Int

    /// The stream that starts at entry `start`, or `nil` if none does (not a file, or one that continues a stream).
    init?(_ archive: ArchiveStorage, startingAt start: Int) {
        guard archive.catalog.kind(start) == .file, archive.streamStart(of: start) == start else { return nil }
        self.archive = archive
        first = start
        var end = start + 1
        // Up to the next compressed file that starts a stream: each entry is passed once for all the streams together.
        if archive.isInStream(start) {
            for index in end..<archive.catalog.count where archive.isInStream(index) {
                guard archive.streamStart(of: index) == start else { break }
                end = index + 1
            }
        }
        self.end = end
    }

    /// The stream whose files are `files` (``StreamGroups/files(_:)``'s, never empty).
    init(_ archive: ArchiveStorage, of files: ArraySlice<Int>) {
        self.archive = archive
        first = files[files.startIndex]
        end = files[files.endIndex - 1] + 1
    }

    /// How many streams `archive` has.
    static func count(_ archive: ArchiveStorage) -> Int {
        var count = 0
        for index in 0..<archive.catalog.count where archive.catalog.kind(index) == .file && archive.streamStart(of: index) == index {
            count += 1
        }
        return count
    }

    /// Whether the stream is one file.
    var isOneFile: Bool { end == first + 1 }

    struct Iterator: IteratorProtocol {
        fileprivate let files: StreamFiles
        fileprivate var index: Int

        mutating func next() -> Int? {
            while index < files.end {
                defer { index += 1 }
                if files.archive.streamStart(of: index) == files.first { return index }
            }
            return nil
        }
    }

    func makeIterator() -> Iterator { Iterator(files: self, index: first) }
}
