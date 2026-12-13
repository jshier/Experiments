import Bytes
import BytesCompression
import Darwin
public import Disk
public import System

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
/// StuffIt X's encryption throws ``StuffItError/encrypted(_:)``.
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

    /// Opens the archive at `path`: maps it and reads its headers. A Windows self-extractor (`.exe`) is read from the
    /// archive appended to its program.
    ///
    /// - Throws: ``StuffItError/disk(_:)`` if it can't be opened; ``StuffItError/notAStuffItArchive``;
    ///   ``StuffItError/unsupportedFormat(_:)`` for StuffIt X; ``StuffItError/truncated(_:)`` and
    ///   ``StuffItError/invalidHeader(_:)`` for damaged headers.
    public init(path: FilePath) throws(StuffItError) {
        let file: MappedFile
        do throws(DiskError) {
            file = try MappedFile(path: path)
        } catch {
            throw .disk(error)
        }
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
    static func resourceFork(of path: FilePath) -> [UInt8]? {
        let name = "com.apple.ResourceFork"
        // Unsafe: C strings for the call. Safe: valid for the call; a null buffer asks only the size.
        let size = unsafe path.withPlatformString { unsafe getxattr($0, name, nil, 0, 0, 0) }
        guard size > 0, size <= 1 << 20 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        // Unsafe: the array's storage. Safe: `getxattr` writes at most `size` bytes, the array's count.
        let read = bytes.withUnsafeMutableBytes { buffer in
            unsafe path.withPlatformString { unsafe getxattr($0, name, buffer.baseAddress, size, 0, 0) }
        }
        guard read > 0 else { return nil }
        bytes.removeLast(size - min(size, read))
        return bytes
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
            var records = try StuffIt5.catalog(bytes, base: range.lowerBound)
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
        case .stuffItX:
            return nil
        }
    }

    /// A fork's decoded bytes, checked against its CRC-16.
    ///
    /// - Parameters:
    ///   - entry: A file of this archive.
    ///   - fork: Which fork.
    ///   - password: The password, for an encrypted fork.
    /// - Returns: The bytes; empty for a fork the entry doesn't have.
    /// - Throws: ``StuffItError/unsupportedMethod(_:_:)``, ``StuffItError/encrypted(_:)``,
    ///   ``StuffItError/passwordRequired(_:)``, ``StuffItError/incorrectPassword(_:)``, ``StuffItError/truncated(_:)``,
    ///   ``StuffItError/decoding(_:_:)``, ``StuffItError/crcMismatch(_:expected:actual:)``.
    public func contents(of entry: StuffItEntry, fork: StuffItFork.Kind = .data, password: String? = nil) async throws(StuffItError) -> [UInt8] {
        guard let stored = fork == .data ? entry.dataFork : entry.resourceFork else { return [] }
        // A reader for this call: a decoder and its buffer (extraction and `verify()` keep one per writer or run).
        var reader = ForkReader()
        var bytes: [UInt8] = []
        // The header's size, believed up to 16 MiB: past it the array grows as the fork decodes.
        bytes.reserveCapacity(min(stored.size, 1 << 24))
        try await reader.decode(stored, of: entry.path, in: self, password: password.map(Self.passwordBytes)) { (piece: RawSpan) throws(StuffItError) in
            // Unsafe: the piece's bytes, copied. Safe: read during the call.
            piece.withUnsafeBytes { unsafe bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    /// Decodes every fork and checks its CRC-16, one after another.
    ///
    /// - Parameter password: The password, for encrypted forks (without it, they fail
    ///   ``StuffItError/passwordRequired(_:)``).
    /// - Returns: The forks that failed, in the archive's order.
    /// - Throws: ``StuffItError/cancelled`` if cancelled before every fork was checked.
    public func verify(password: String? = nil) async throws(StuffItError) -> [StuffItFailure] {
        let password = password.map(Self.passwordBytes)
        var reader = ForkReader()
        let entries = entries
        // Nothing per entry but its forks, read from its header: a path is made only for a failure. The resource fork
        // first, as the archive stores them.
        var failed: [(position: Int, isData: Bool, failure: StuffItFailure)] = []
        if format == .stuffItX {
            // In their streams' order, so a solid stream decodes once (the reader goes on from the last fork); the
            // failures listed in the entries' order.
            var forks: [(position: Int, isData: Bool, fork: StuffItFork)] = []
            forks.reserveCapacity(entries.count * 2)
            for position in entries.indices where !records[position].isDirectory {
                let pair = entries.forks(of: position)
                if let fork = pair.resource { forks.append((position, false, fork)) }
                if let fork = pair.data { forks.append((position, true, fork)) }
            }
            forks.sort { ($0.fork.stream, $0.fork.offset, $0.position) < ($1.fork.stream, $1.fork.offset, $1.position) }
            for (position, isData, fork) in forks {
                try await check(fork, of: position, isData: isData, entries: entries, reader: &reader, password: password, failed: &failed)
            }
            failed.sort { ($0.position, $0.isData ? 1 : 0) < ($1.position, $1.isData ? 1 : 0) }
        } else {
            for position in entries.indices where !records[position].isDirectory {
                let pair = entries.forks(of: position)
                if let fork = pair.resource {
                    try await check(fork, of: position, isData: false, entries: entries, reader: &reader, password: password, failed: &failed)
                }
                if let fork = pair.data {
                    try await check(fork, of: position, isData: true, entries: entries, reader: &reader, password: password, failed: &failed)
                }
            }
        }
        return failed.map(\.failure)
    }

    /// Decodes a fork for ``verify(password:)``, adding its failure to `failed`.
    ///
    /// - Throws: ``StuffItError/cancelled``.
    private nonisolated(nonsending) func check(
        _ fork: StuffItFork, of position: Int, isData: Bool, entries: StuffItEntries, reader: inout ForkReader, password: [UInt8]?,
        failed: inout [(position: Int, isData: Bool, failure: StuffItFailure)]
    ) async throws(StuffItError) {
        if Task.isCancelled { throw .cancelled }
        do throws(StuffItError) {
            try await reader.decode(fork, of: "", in: self, password: password) { (_: RawSpan) throws(StuffItError) in }
        } catch {
            let path = entries.path(of: position)
            failed.append((position, isData, StuffItFailure(path: path, fork: isData ? .data : .resource, error: error.named(path))))
        }
    }
}

/// A fork that failed to read.
public struct StuffItFailure: Error, Sendable, Hashable, CustomStringConvertible {
    /// The entry's path.
    public let path: String
    /// Which fork.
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

public extension StuffItError {
    /// Whether this is a cancellation, whoever noticed it.
    var isCancellation: Bool {
        self == .cancelled || self == .disk(.cancelled)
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

    public var description: String {
        switch self {
        case .classic: "StuffIt"
        case .stuffIt5: "StuffIt 5"
        case .stuffItX: "StuffIt X"
        }
    }
}
