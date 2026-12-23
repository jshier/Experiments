import Bytes
public import BytesAsync
import BytesCompression
public import Disk
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A StuffIt archive, opened: mapped, its headers read, its entries listed. Read with ``contents(of:fork:)`` and
/// ``verify()``.
///
/// ```swift
/// let archive = try StuffItArchive(path: FilePath("/tmp/Old Stuff.sit"))
/// for entry in archive.entries { print(entry.path, entry.dataFork?.size ?? 0) }
/// let failures = try await archive.verify()
/// ```
///
/// Formats: the classic container (StuffIt 1.5–4.5, `SIT!` and the Installer's `ST??`), StuffIt 5's (StuffIt 5–8's
/// `.sit`, Mac `.sea`, Windows `.exe`), and StuffIt X's (`.sitx`). Every method StuffIt wrote but StuffIt X's Blend and
/// its preprocessing filters (M68k, English, and the rest) decodes; others throw ``StuffItError/unsupportedMethod(_:_:)`` when read. Encrypted
/// classic and StuffIt 5 forks decode with the password (classic ones also need the archive file's resource fork);
/// StuffIt X's encryption and Compact Pro's throw ``StuffItError/encrypted(_:)``.
public struct StuffItArchive: Sendable {
    /// The archive's path.
    public let path: FilePath
    /// Its container.
    public let format: StuffItFormat
    let file: MappedFile
    /// Where the archive is in the mapping: all of it, or a wrapper's data fork (MacBinary, AppleSingle). Records'
    /// offsets are the mapping's.
    let range: Range<Int>
    let records: [Record]
    /// Whether names are read as UTF-8 rather than Mac Roman (``namesAreUTF8(_:in:)``).
    let namesAreUTF8: Bool
    /// StuffIt X's decoded catalog, which its records' names are ranges of (the other containers' names are in the
    /// mapping).
    var names: [UInt8] = []
    /// How many of a StuffIt 5 archive's headers don't match their CRCs. They're read, as unar reads them: some tools' never
    /// do. (A classic archive's must match.)
    public private(set) var damagedHeaderCount = 0
    /// StuffIt X's data streams, which its forks are slices of.
    var streams: [StuffItX.Stream] = []
    /// A classic archive's `MKey` resource (from the archive file's resource fork), which its encrypted forks' keys need.
    var masterKey: InlineArray<8, UInt8>?
    /// A StuffIt 5 archive's password check (`StuffIt5.passwordHash(_:base:)`).
    var passwordHash: InlineArray<5, UInt8>?

    /// Whether `bytes` start with a signature this reads: classic StuffIt's, StuffIt 5's, or StuffIt X's (see
    /// ``StuffItArchive``).
    public static func hasMagic(_ bytes: RawSpan) -> Bool {
        Classic.hasMagic(bytes) || StuffIt5.hasMagic(bytes) || StuffItX.hasMagic(bytes)
    }

    /// Whether `bytes`, a whole file, are a Compact Pro archive. It has no signature but its first byte, 1: its directory, at its end,
    /// is what says so, by its CRC-32. (``hasMagic(_:)``, which a file's first bytes are enough for, doesn't recognize one.)
    public static func isCompactPro(_ bytes: RawSpan) -> Bool {
        CompactPro.isArchive(bytes)
    }

    /// Whether a file of `size` bytes starting with `prefix` (8 bytes or more) could be a Compact Pro archive, so that reading all of
    /// it is worth it (``isCompactPro(_:)``): one file in thousands is by accident.
    public static func mayBeCompactPro(_ prefix: RawSpan, size: Int) -> Bool {
        CompactPro.isPlausible(prefix, size: size)
    }

    /// Opens the archive at `path`: maps it and reads its headers. A Windows self-extractor (`.exe`) is read from the
    /// archive appended to its program.
    ///
    /// - Throws: ``StuffItError/disk(_:)`` if it can't be opened; ``StuffItError/notAStuffItArchive``;
    ///   ``StuffItError/unsupportedFormat(_:)`` for StuffIt X; ``StuffItError/truncated(_:)`` and
    ///   ``StuffItError/invalidHeader(_:)`` for damaged headers.
    public init(path: FilePath) throws(StuffItError) {
        let file = try rethrowing(as: StuffItError.disk) { () throws(DiskError) in try MappedFile(path: path) }
        // A Windows self-extractor: the archive after the program.
        let range = Self.isStuffIt(file.bytes) ? nil : SelfExtractor.archiveRange(file.bytes)
        try self.init(file: file, range: range ?? 0..<file.count, path: path)
        // A classic archive with encrypted forks: its `MKey` is in the file's own resource fork (an archive copied
        // from a Mac disk). Read only then, so other archives cost no system call.
        if format == .classic, masterKey == nil, hasEncryptedForks, let resourceFork = Self.resourceFork(of: path) {
            masterKey = Self.masterKey(in: resourceFork)
        }
    }

    /// The `com.apple.ResourceFork` extended attribute of the file at `path`, up to 1 MiB; `nil` without one.
    /// (None on Linux, which has no resource forks: ``ExtendedAttributes``.)
    static func resourceFork(of path: FilePath) -> [UInt8]? {
        guard let fork = ExtendedAttributes.value(
            "com.apple.ResourceFork", ofItemAt: path, followingSymbolicLink: true, maximumCount: 1 << 20
        ), !fork.isEmpty else { return nil }
        return fork
    }

    /// The 8 bytes of a resource fork's `MKey` resource 0, if it has one of that size.
    static func masterKey(in resourceFork: [UInt8]) -> InlineArray<8, UInt8>? {
        guard let key = ResourceFork.resource(0x4D4B_6579, id: 0, in: resourceFork.span.bytes), key.count == 8 else { return nil }
        var masterKey = InlineArray<8, UInt8>(repeating: 0)
        for index in 0..<8 {
            masterKey[index] = resourceFork[key.lowerBound + index]
        }
        return masterKey
    }

    /// Reads the headers of the archive at `range` of the mapping `file` (a wrapper's data fork, or the whole file):
    /// the archive keeps the mapping. `resourceFork` is the archive file's resource fork, if it has one (a wrapper's):
    /// a classic archive's encrypted forks need its `MKey` resource.
    ///
    /// - Throws: As ``init(path:)``.
    public init(file: MappedFile, range: Range<Int>, path: FilePath, resourceFork: [UInt8]? = nil) throws(StuffItError) {
        precondition(range.lowerBound >= 0 && range.upperBound <= file.count, "a range outside the mapping")
        self.path = path
        self.file = file
        self.range = range
        // Bounds end where the archive does; offsets are the mapping's.
        let bytes = file.bytes.extracting(..<range.upperBound)
        let head = bytes.extracting(range.lowerBound...)
        if Classic.hasMagic(head) {
            format = .classic
            var records = try Classic.catalog(bytes, base: range.lowerBound)
            try Record.checkDepth(&records)
            self.records = records
            masterKey = resourceFork.flatMap(Self.masterKey(in:))
        } else if StuffIt5.hasMagic(head) {
            format = .stuffIt5
            var records = try StuffIt5.catalog(bytes, base: range.lowerBound, mismatched: &damagedHeaderCount)
            try Record.checkDepth(&records)
            self.records = records
            passwordHash = StuffIt5.passwordHash(bytes, base: range.lowerBound)
        } else if StuffItX.hasMagic(head) {
            format = .stuffItX
            let listing = try StuffItX.listing(bytes, base: range.lowerBound)
            var records = StuffItX.records(from: listing)
            try Record.checkDepth(&records)
            self.records = records
            names = listing.catalog
            streams = listing.streams
            namesAreUTF8 = Self.namesAreUTF8(records, in: listing.catalog.span.bytes)
            return
        } else if head.byteCount > 0, head.byte(at: 0) == CompactPro.marker {
            format = .compactPro
            let directory: CompactPro.Directory
            do throws(StuffItError) {
                directory = try CompactPro.directory(bytes, base: range.lowerBound)
            } catch {
                // With so little a signature, a directory that isn't there says it's something else, unless its name says it is one.
                guard let name = path.extension?.lowercased(), name == "cpt" || name == "sea" else { throw .notAStuffItArchive }
                throw head.byteCount > 1 && head.byte(at: 1) > 1 ? CompactPro.mayBeSetMember(head.byte(at: 1), error) : error
            }
            var records = try CompactPro.catalog(bytes, directory, base: range.lowerBound)
            try Record.checkDepth(&records)
            self.records = records
        } else {
            if let format = Self.otherFormat(head) { throw .unsupportedFormat(format) }
            throw .notAStuffItArchive
        }
        namesAreUTF8 = Self.namesAreUTF8(records, in: bytes)
    }

    /// Whether every name is valid UTF-8 and one at least isn't ASCII: then all of them are read as UTF-8 (StuffIt on
    /// Mac OS X wrote names so), otherwise as Mac Roman. One choice per archive, as unar makes it (its encoding detector
    /// reads every name; Mac Roman text is valid UTF-8 only by rare accident: `√©` is `é`).
    static func namesAreUTF8(_ records: [Record], in bytes: RawSpan) -> Bool {
        var multibyte = false
        for index in records.indices {
            // Two fields, not the record (copying one copies both forks).
            let start = records[index].nameStart, count = records[index].nameCount
            let name = bytes.extracting(start..<(start + count))
            guard let text = UTF8Span(validating: name) else { return false }
            multibyte = multibyte || !text.isKnownASCII
        }
        return multibyte
    }

    /// The name of a StuffIt format this can't read yet that `bytes` start with, or `nil`.
    static func otherFormat(_ bytes: RawSpan) -> String? {
        func starts(with text: StaticString) -> Bool {
            let count = text.utf8CodeUnitCount
            guard bytes.byteCount >= count else { return false }
            // Unsafe: the literal's bytes. Safe: `count` bytes of static storage.
            let literal = unsafe UnsafeRawBufferPointer(start: text.utf8Start, count: count)
            return unsafe bytes.extracting(first: count).bytesEqual(RawSpan(_unsafeBytes: literal))
        }
        if starts(with: "StuffIt?") { return "StuffIt X (StuffIt? variant)" }
        return nil
    }

    /// Every entry, in the archive's order (a folder before its entries).
    public var entries: StuffItEntries { StuffItEntries(archive: self) }

    /// The archive's size in bytes, and what its header says it is (`nil` for StuffIt X, whose header doesn't): more for one
    /// cut short, which reads as whole when the cut comes between entries.
    public var byteCount: Int { range.count }
    public var statedByteCount: Int? {
        switch format {
        case .classic: (try? file.bytes.read(Classic.ArchiveHeader.self, at: range.lowerBound)).map { Int($0.totalSize) }
        case .stuffIt5: (try? file.bytes.read(StuffIt5.ArchiveHeader.self, at: range.lowerBound)).map { Int($0.totalSize) }
        // Its directory is the last thing in it.
        case .compactPro: (try? CompactPro.directory(file.bytes.extracting(..<range.upperBound), base: range.lowerBound)).map { $0.entries.upperBound - range.lowerBound }
        default: nil
        }
    }

    /// Ends this copy's use of the archive. (The mapping goes with the last copy.)
    public func close() {}

    /// Whether any fork is encrypted: reading it needs a password (``passwordMatches(_:)``).
    public var hasEncryptedForks: Bool {
        records.contains { $0.dataFork?.isEncrypted == true || $0.resourceFork?.isEncrypted == true }
    }

    /// Whether `password` passes the archive's check: StuffIt 5's hash, or the classic verifier (with the `MKey` its
    /// resource fork gave). `nil` when there's nothing to check it against: no encrypted fork, StuffIt X, or a classic
    /// archive without its `MKey` (its forks can't be decrypted).
    public func passwordMatches(_ password: String) -> Bool? {
        guard hasEncryptedForks else { return nil }
        let bytes = Self.passwordBytes(password)
        switch format {
        case .classic:
            guard let masterKey else { return nil }
            return StuffItDES.archiveKey(password: bytes, masterKey: masterKey) != nil
        case .stuffIt5:
            guard let passwordHash else { return nil }
            return Self.stuffIt5Key(bytes, matching: passwordHash) != nil
        case .stuffItX, .compactPro:
            return nil
        }
    }

    /// A fork's decoded bytes, checked against its CRC-16 (Compact Pro's: against the CRC-32 it shares with the file's other fork, which is
    /// decoded too).
    ///
    /// - Parameters:
    ///   - entry: A file of this archive.
    ///   - fork: Which fork.
    ///   - password: The password, for an encrypted fork.
    /// - Returns: The bytes; empty for a fork the entry doesn't have.
    /// - Throws: ``StuffItError/unsupportedMethod(_:_:)``, ``StuffItError/encrypted(_:)``,
    ///   ``StuffItError/passwordRequired(_:)``, ``StuffItError/incorrectPassword(_:)``, ``StuffItError/truncated(_:)``,
    ///   ``StuffItError/decoding(_:_:)``, ``StuffItError/crcMismatch(_:expected:actual:)``,
    ///   ``StuffItError/sharedCRCMismatch(_:expected:actual:)``, ``StuffItError/otherVolume(_:)``.
    public func contents(of entry: StuffItEntry, fork: StuffItFork.Kind = .data, password: String? = nil) async throws(StuffItError) -> [UInt8] {
        guard let stored = fork == .data ? entry.dataFork : entry.resourceFork else { return [] }
        // A reader for this call: a decoder and its buffer (extraction and `verify()` keep one per writer or run).
        var reader = ForkReader()
        var bytes: [UInt8] = []
        // The header's size, believed up to 16 MiB: past it the array grows as the fork decodes.
        bytes.reserveCapacity(min(stored.size, 1 << 24))
        if format == .compactPro {
            // Both forks, for the CRC they share.
            do throws(StuffItError) {
                try await reader.decodeFile(resourceFork: entry.resourceFork, dataFork: entry.dataFork, in: self) { (kind, piece: RawSpan) throws(StuffItError) in
                    // Unsafe: the piece's bytes, copied. Safe: read during the call.
                    if kind == fork { piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) } }
                }
            } catch {
                throw error.named(entry.path)
            }
            return bytes
        }
        try await reader.decode(stored, of: entry.path, in: self, password: password.map(Self.passwordBytes)) { (piece: RawSpan) throws(StuffItError) in
            // Unsafe: the piece's bytes, copied. Safe: read during the call.
            piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    /// Decodes every fork and checks its CRC (as ``contents(of:fork:password:)``), on every core by default, largest forks first; StuffIt X's one after
    /// another, in their streams' order (a solid stream decodes once, going on from the last fork).
    ///
    /// - Parameters:
    ///   - workers: The most forks to decode at once.
    ///   - password: The password, for encrypted forks (without it, they fail
    ///     ``StuffItError/passwordRequired(_:)``).
    /// - Returns: The forks that failed, in the archive's order (a file's resource fork first, as it's stored).
    /// - Throws: ``StuffItError/cancelled`` if cancelled before every fork was checked.
    public func verify(workers: Int = SystemResources.current.cores, password: String? = nil) async throws(StuffItError) -> [StuffItFailure] {
        let checks = ForkChecks(archive: self, password: password.map(Self.passwordBytes))
        // Nothing per entry but its forks, read from its header: a path is made only for a failure.
        guard format == .stuffItX else {
            guard let failures = await checkEach(checks, workers: workers) else { throw .cancelled }
            return failures.map { failure(of: $0.item, $0.error) }
        }
        var reader = checks.makeState()
        var forks: [(item: Int, fork: StuffItFork)] = []
        forks.reserveCapacity(checks.itemCount)
        for item in 0..<checks.itemCount {
            if let fork = checks.fork(item) { forks.append((item, fork)) }
        }
        forks.sort { ($0.fork.stream, $0.fork.offset, $0.item) < ($1.fork.stream, $1.fork.offset, $1.item) }
        var failed: [(item: Int, error: StuffItError)] = []
        for (item, _) in forks {
            if Task.isCancelled { throw .cancelled }
            switch await checks.check(item, with: &reader) {
            case .intact: break
            case let .failed(error): failed.append((item, error))
            case .stopped: throw .cancelled
            }
        }
        failed.sort { $0.item < $1.item }
        return failed.map { failure(of: $0.item, $0.error) }
    }

    /// The failure of one of ``ForkChecks``' items.
    private func failure(of item: Int, _ error: StuffItError) -> StuffItFailure {
        let path = entries.path(of: item / 2)
        return StuffItFailure(path: path, fork: item % 2 == 0 ? .resource : .data, error: error.named(path))
    }
}

/// An archive's forks as `checkEach` checks them, two items an entry: its resource fork, then its data fork. (Compact Pro's two have one
/// check, so one of them is the file's: the data fork, or the resource fork of a file whose data fork is empty.)
private struct ForkChecks: ItemChecker {
    let archive: StuffItArchive
    let password: [UInt8]?

    var itemCount: Int { archive.records.count * 2 }

    /// The item's fork, if its entry is a file with one.
    func fork(_ item: Int) -> StuffItFork? {
        // Its fields where they are: a copy of the archive (`entries`) retains what every worker shares.
        guard !archive.records[item / 2].isDirectory else { return nil }
        if archive.format == .compactPro, let resourceFork = archive.records[item / 2].resourceFork {
            let hasData = archive.records[item / 2].dataFork.map { $0.size > 0 } ?? false
            return (item % 2 == 1) != hasData ? nil : hasData ? archive.records[item / 2].dataFork : resourceFork
        }
        return item % 2 == 0 ? archive.records[item / 2].resourceFork : archive.records[item / 2].dataFork
    }

    func size(of item: Int) -> UInt64? {
        guard let fork = fork(item) else { return nil }
        // Compact Pro: both forks'.
        guard archive.format == .compactPro, item % 2 == 1 else { return UInt64(fork.size) }
        return UInt64(fork.size + (archive.records[item / 2].resourceFork?.size ?? 0))
    }

    func makeState() -> ForkReader { ForkReader(readsWhole: true) }

    nonisolated(nonsending) func check(_ item: Int, with reader: inout ForkReader) async -> ItemCheck<StuffItError> {
        do throws(StuffItError) {
            guard let fork = fork(item) else { return .intact }
            if archive.format == .compactPro {
                let resourceFork = archive.records[item / 2].resourceFork, dataFork = archive.records[item / 2].dataFork
                try await reader.decodeFile(resourceFork: resourceFork, dataFork: dataFork, in: archive) { (_, _: RawSpan) throws(StuffItError) in
                    if Task.isCancelled { throw .cancelled }
                }
                return .intact
            }
            try await reader.decode(fork, of: "", in: archive, password: password) { (_: RawSpan) throws(StuffItError) in
                if Task.isCancelled { throw .cancelled }
            }
            return .intact
        } catch {
            return error == .cancelled ? .stopped : .failed(error)
        }
    }
}

/// A fork that failed to read.
public struct StuffItFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// The entry's path.
    public let path: String
    /// Which fork (for a Compact Pro file, whose forks share a check, its data fork, or its resource fork if that's all it has).
    public let fork: StuffItFork.Kind
    /// Why.
    public let error: StuffItError

    public var description: String {
        "\(path) (\(fork == .data ? "data" : "resource") fork): \(error)"
    }
}

extension StuffItError: Hashable {
    public func hash(into hasher: inout Hasher) {
        hasher.combine(description)
    }
}

public extension StuffItArchive {
    /// Whether `bytes` start with any StuffIt signature: the classic and StuffIt 5 ones this reads (``hasMagic(_:)``), or
    /// StuffIt X's, which it recognizes and refuses (``StuffItError/unsupportedFormat(_:)``).
    static func isStuffIt(_ bytes: RawSpan) -> Bool {
        hasMagic(bytes) || otherFormat(bytes) != nil
    }

    /// Whether `bytes` (a whole file) are a Windows self-extractor with a StuffIt archive appended (StuffIt 6.5 through
    /// 2010's `.exe`; the archive can be one this refuses, StuffIt X).
    static func isSelfExtractor(_ bytes: RawSpan) -> Bool {
        SelfExtractor.archiveRange(bytes) != nil
    }
}

/// A StuffIt archive's container.
public enum StuffItFormat: Sendable, Hashable, CustomStringConvertible {
    /// StuffIt 1.5–4.5 (`SIT!`, the Installer's `ST??`).
    case classic
    /// StuffIt 5–8's `.sit` (`StuffIt (c)1997-…`).
    case stuffIt5
    /// StuffIt X's `.sitx` (`StuffIt!`, StuffIt 7 through 2011).
    case stuffItX
    /// Compact Pro's `.cpt`, and its self-extracting `.sea`: another program's, whose archives hold what StuffIt's do.
    case compactPro

    public var description: String {
        switch self {
        case .classic: "StuffIt"
        case .stuffIt5: "StuffIt 5"
        case .stuffItX: "StuffIt X"
        case .compactPro: "Compact Pro"
        }
    }
}
