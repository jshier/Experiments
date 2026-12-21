import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CDiskLinux
import Glibc
#endif

// Single files outside a destination: the archive an extractor reads (mapped), and one file written at a path of the
// caller's choosing (a decrypted stream). Their errors are `Errno` and `DiskError` as the kernel gave them: these are
// the caller's own paths, so no link or containment rule applies.

/// A read-only memory mapping of a file, unmapped on deinit: an archive, read in place.
///
/// The bytes have a stable address for the life of the object, so work on them can span `await`s and tasks without
/// copying (unlike `Data(contentsOf:options: .alwaysMapped)`, whose bytes are reachable only inside a closure).
/// `Sendable`: the mapping is read-only and never changes.
///
/// ```swift
/// let archive = try MappedFile(path: FilePath("/tmp/a.zip"))
/// let directory = try parse(archive.bytes)          // a RawSpan borrowing `archive`
/// ```
///
/// If another process truncates the file while it's mapped, reading past its new end faults (`SIGBUS`), as with any
/// mapping: map files that stay put.
@safe
public final class MappedFile: Sendable {
    // Unsafe (the attribute): a raw pointer in a `Sendable` class. Safe: immutable, read-only memory that lives
    // exactly as long as `self`.
    @usableFromInline nonisolated(unsafe) let base: UnsafeRawPointer?
    /// The mapping's size in bytes.
    public let count: Int
    /// Whether the mapping holds no bytes (an empty file).
    public var isEmpty: Bool {
        count == 0
    }

    /// Bytes mapped before `base`: a range's start rounded down to a page (`mmap` maps from page boundaries).
    private let lead: Int

    /// How the mapping will be read: advice for the kernel's read-ahead.
    public enum Access: Sendable {
        /// Here and there (an index, then entries in any order): the kernel's default.
        case random
        /// Front to back, once (`MADV_SEQUENTIAL`): pages behind the reader can go.
        case sequential
    }

    /// What's mapped: the file itself, or a private copy of it that no one else can truncate.
    ///
    /// A mapped file truncated by someone else while it's read faults on some volumes: on FAT and exFAT (USB sticks, SD
    /// cards) a read past the new end raises `SIGBUS` and ends the process; on APFS and HFS+ the mapping keeps its
    /// bytes (measured on macOS 27, cold pages and cached alike: Disk/RESULTS.md, 2026-11-23).
    public enum Source: Sendable {
        /// The file itself on APFS and HFS+, a private copy elsewhere (FAT, exFAT, network volumes, anything else).
        case automatic
        /// The file itself, wherever it is: a truncation by someone else can end the process on some volumes.
        case file
        /// Always a private copy.
        case copy
    }

    /// Whether this maps a private copy of the file (an unlinked temporary file on the internal volume) rather than
    /// the file itself.
    public let isPrivateCopy: Bool

    /// Maps the whole file at `path` (Disk's ``InputFile``, then ``InputFile/map(access:)``), or a private copy of it
    /// where a truncated mapping would fault (`source`).
    ///
    /// The copy is the whole file read once, before the mapping returns: on a USB stick, the time it takes to read the
    /// archive, which a mapping would have spent in page faults later. It's made in the user's temporary directory and
    /// unlinked at once (its blocks go when the mapping does). If it can't be made (no room), the file itself is mapped.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` with `open`'s, `fstat`'s, or `mmap`'s error.
    public convenience init(path: FilePath, access: Access = .random, source: Source = .automatic) throws(DiskError) {
        let file = try InputFile(path)
        // The mapping outlives the descriptor: closed as soon as the file is mapped.
        defer { file.close() }
        var descriptor = file.descriptorForMapping
        let copy = switch source {
        case .file: Int32(-1)
        case .copy: Self.privateCopy(of: descriptor)
        case .automatic: Self.truncationFaults(descriptor) ? Self.privateCopy(of: descriptor) : -1
        }
        var count = file.count
        if copy >= 0 {
            descriptor = copy
            // The copy holds what the file held as it was copied: one cut short since it was opened has a shorter copy,
            // and a mapping past the end of its file faults (`SIGBUS`). Mapped as far as the copy goes.
            var info = stat()
            guard Sys.fstat(copy, &info) == 0 else {
                let code = errno
                Sys.close(copy)
                throw .system("stat", path: path.string, code: code)
            }
            count = min(count, Int(info.st_size))
        }
        defer { if copy >= 0 { Sys.close(copy) } }
        let (base, lead): (UnsafeRawPointer?, Int)
        do throws(Errno) {
            // Unsafe: the mapping's address. Safe: handed straight to `self.init`, which owns it.
            unsafe (base, lead) = try Self.map(descriptor, range: 0..<count, access: access)
        } catch {
            throw .system("mmap", path: path.string, error)
        }
        // Unsafe: the mapping just made, `count` bytes after `lead`. Safe: owned from here by `self`.
        unsafe self.init(base: base, count: count, lead: lead, isPrivateCopy: copy >= 0)
    }

    /// Whether a mapping of `descriptor`'s file can fault when someone else truncates it: true except on APFS and HFS+
    /// (and when the volume can't be asked). ``Source/automatic``'s rule.
    static func truncationFaults(_ descriptor: Int32) -> Bool {
        #if !canImport(Darwin)
        // Linux: a mapping faults past a truncated end on every file system, but archives are mapped directly, as
        // Linux's own tools map them: a private copy of every archive costs its size in time and space.
        return false
        #else
        guard let volume = Volume(descriptor) else { return true }
        return !volume.keepsTruncatedMappings
        #endif
    }

    /// Whether a mapping of `descriptor`'s file can fault (`SIGBUS`) while it's read: when someone else truncates the
    /// file (any file system but APFS and HFS+), or when the volume goes away under it (a network volume, or storage
    /// the user can remove: an external disk, a disk image, wherever its own file lives), as positioned reads, which
    /// fail with an error instead, never do. One `fstatfs` (``mappingCanFault(keepsTruncatedMappings:isLocal:isRemovable:)``).
    static func mappingCanFault(_ descriptor: Int32) -> Bool {
        #if !canImport(Darwin)
        // Linux: as ``truncationFaults(_:)`` (Linux's own tools map archives directly).
        return false
        #else
        guard let volume = Volume(descriptor) else { return true }
        return mappingCanFault(keepsTruncatedMappings: volume.keepsTruncatedMappings, isLocal: volume.isLocal, isRemovable: volume.isRemovable)
        #endif
    }

    /// The rule of ``mappingCanFault(_:)``: a mapping can't fault only on a local, internal volume (not removable) whose
    /// file system keeps a truncated mapping's bytes.
    ///
    /// Removable is the kernel's `MNT_REMOVABLE` ("storage which can be removed from the system by the user"): set for
    /// external disks (USB, Thunderbolt) and every disk image (the simulators' runtimes, a mounted `.dmg`, wherever the
    /// image is), clear for the internal disk's volumes (macOS 27.3: `/`, the data volume, the temporary directory's).
    /// Foundation's `volumeIsInternal` agrees, but answers through Disk Arbitration; `volumeIsRemovable` and
    /// `volumeIsEjectable` describe the media and the drive, and are false for an external disk.
    package static func mappingCanFault(keepsTruncatedMappings: Bool, isLocal: Bool, isRemovable: Bool) -> Bool {
        !(keepsTruncatedMappings && isLocal && !isRemovable)
    }

    #if canImport(Darwin)
    /// What one `fstatfs` says about a file's volume, for whether mapping it can fault.
    private struct Volume {
        /// APFS or HFS+: a mapping keeps its bytes when someone else truncates the file (Disk/RESULTS.md, 2026-11-23).
        var keepsTruncatedMappings: Bool
        /// `MNT_LOCAL`: not a network volume.
        var isLocal: Bool
        /// `MNT_REMOVABLE`: an external disk or a disk image.
        var isRemovable: Bool

        init?(_ descriptor: Int32) {
            var volume = statfs()
            Sys.countOther()
            // Unsafe: a pointer to `volume` to `fstatfs`. Safe: it writes one `statfs` into the local, during the call.
            guard unsafe fstatfs(descriptor, &volume) == 0 else { return nil }
            // Unsafe: the type's name, a NUL-terminated C string in the fixed-size field. Safe: `fstatfs` filled it,
            // terminated within `MFSTYPENAMELEN` bytes; read only inside the closure.
            let name = withUnsafeBytes(of: volume.f_fstypename) { unsafe String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self)) }
            keepsTruncatedMappings = name == "apfs" || name == "hfs"
            isLocal = volume.f_flags & UInt32(MNT_LOCAL) != 0
            isRemovable = volume.f_flags & UInt32(MNT_REMOVABLE) != 0
        }
    }
    #endif

    /// An open descriptor (read and write) on a new, empty file in the user's temporary directory, unlinked at once: no
    /// one else can open or truncate it, and its blocks go with the last descriptor or mapping. For bytes decoded out of
    /// another file and then read as a mapping (``init(_:count:access:)``); the caller closes it with
    /// ``closeTemporaryFile(_:)``.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` with `mkstemp`'s error, or `ENOENT` if there's no temporary directory.
    public static func unlinkedTemporaryFile() throws(DiskError) -> FileDescriptor {
        #if !canImport(Darwin)
        // Linux: `$TMPDIR` (or `/tmp`); an `O_TMPFILE` there, never named, where the file system makes them.
        // Unsafe: `getenv`'s string, copied at once. Safe: NUL-terminated, read before anything could change the
        // environment.
        let variable = unsafe getenv("TMPDIR").flatMap { unsafe String(validatingCString: $0) } ?? ""
        let directory = variable.isEmpty ? "/tmp" : variable
        // Unsafe: the directory's C string to `open`. Safe: Swift's temporary, valid for the call.
        let unnamed = unsafe Glibc.open(directory, disk_O_TMPFILE | O_RDWR | O_CLOEXEC, 0o600)
        if unnamed >= 0 {
            #if DEBUG
            SyscallFaults.recordOpen(unnamed)
            #endif
            Sys.countOther()
            return FileDescriptor(rawValue: unnamed)
        }
        var template = Array((directory.hasSuffix("/") ? directory : directory + "/").utf8CString.dropLast()) + Array("Disk-mapped-XXXXXX".utf8CString)
        #else
        var directory = [CChar](repeating: 0, count: Int(PATH_MAX))
        // Unsafe: the array's buffer to `confstr`. Safe: `PATH_MAX` bytes, the most it writes with that size.
        let length = directory.withUnsafeMutableBufferPointer { unsafe confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) }
        guard length > 0 else { throw .system("confstr", path: "the temporary directory", .noSuchFileOrDirectory) }
        var template = Array(directory.prefix { $0 != 0 }) + Array("Disk-mapped-XXXXXX".utf8CString)
        #endif
        // Unsafe: the template to `mkstemp`, which replaces its X's in place. Safe: NUL-terminated, the array's own.
        let file = template.withUnsafeMutableBufferPointer { unsafe mkstemp($0.baseAddress!) }
        guard file >= 0 else { throw .system("mkstemp", path: String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self), Errno(rawValue: errno)) }
        #if DEBUG
        SyscallFaults.recordOpen(file)
        #endif
        // Unlinked at once: no one else can open (or truncate) it, and its blocks go with the last reference.
        // Unsafe: the name `mkstemp` wrote, to `unlink`. Safe: NUL-terminated, the array's own.
        _ = template.withUnsafeBufferPointer { unsafe unlink($0.baseAddress!) }
        Sys.countOther()
        return FileDescriptor(rawValue: file)
    }

    /// Closes a descriptor from ``unlinkedTemporaryFile()`` (counted as Disk counts its own closes; a mapping made from
    /// it stays valid).
    public static func closeTemporaryFile(_ descriptor: FileDescriptor) {
        Sys.close(descriptor.rawValue)
    }

    /// A private copy of `descriptor`'s file: an open descriptor on an unlinked temporary file holding its bytes, or -1
    /// if one can't be made.
    static func privateCopy(of descriptor: Int32) -> Int32 {
        guard let copy = try? unlinkedTemporaryFile().rawValue else { return -1 }
        #if canImport(Darwin)
        // Two open descriptors; no state (`nil`, which `fcopyfile` allows).
        let copied = fcopyfile(descriptor, copy, nil, copyfile_flags_t(COPYFILE_DATA)) == 0
        #else
        let copied = Sys.fcopyfile(descriptor, copy, COPYFILE_DATA) == 0
        #endif
        guard copied else {
            Sys.close(copy)
            return -1
        }
        return copy
    }

    /// Maps the first `count` bytes of an open file. The descriptor isn't kept: the caller may close it.
    ///
    /// - Throws: `mmap`'s `Errno`.
    public convenience init(_ descriptor: FileDescriptor, count: Int, access: Access = .random) throws(Errno) {
        try self.init(descriptor, range: 0..<count, access: access)
    }

    /// Maps the bytes in `range` of an open file: ``bytes`` and ``buffer(_:)`` count from `range.lowerBound`. The
    /// descriptor isn't kept.
    ///
    /// - Throws: `mmap`'s `Errno`.
    /// - Precondition: `range` doesn't start below 0.
    public convenience init(_ descriptor: FileDescriptor, range: Range<Int>, access: Access = .random) throws(Errno) {
        // Unsafe: the mapping's address. Safe: handed straight to `self.init`, which owns it.
        let (base, lead) = try unsafe Self.map(descriptor.rawValue, range: range, access: access)
        // Unsafe: the mapping just made, `range.count` bytes after `lead`. Safe: owned from here by `self`.
        unsafe self.init(base: base, count: range.count, lead: lead)
    }

    /// Takes ownership of a mapping: `count` bytes at `base`, mapped from `lead` bytes before it.
    @unsafe
    private init(base: UnsafeRawPointer?, count: Int, lead: Int, isPrivateCopy: Bool = false) {
        // Unsafe: stores the pointer. Safe: the caller's mapping, valid until `deinit` unmaps it.
        unsafe self.base = base
        self.count = unsafe base == nil ? 0 : count
        self.lead = lead
        self.isPrivateCopy = isPrivateCopy
    }

    /// Maps `range` of `descriptor` read-only, from the page that holds its start: the address of its first byte and
    /// how far past the mapping's start that is. `nil` for an empty range (nothing to map).
    @unsafe
    private static func map(_ descriptor: Int32, range: Range<Int>, access: Access) throws(Errno) -> (UnsafeRawPointer?, lead: Int) {
        precondition(range.lowerBound >= 0, "a negative file offset")
        guard !range.isEmpty else { return (nil, 0) }
        let page = Int(getpagesize())
        let start = range.lowerBound & ~(page - 1)
        let lead = range.lowerBound - start
        Sys.countOther()
        // Unsafe: `mmap` returns a raw pointer. Safe: a private read-only mapping of `lead + range.count` bytes from a
        // page boundary, which the caller's `MappedFile` owns and unmaps in `deinit`.
        let mapping = unsafe mmap(nil, lead + range.count, PROT_READ, MAP_PRIVATE, descriptor, off_t(start))
        guard unsafe mapping != MAP_FAILED, let mapping = unsafe mapping else { throw Errno(rawValue: errno) }
        // Unsafe: advice on the mapping. Safe: exactly the range just mapped; advice changes no contents.
        if access == .sequential { _ = unsafe madvise(mapping, lead + range.count, MADV_SEQUENTIAL) }
        // Unsafe: an address in the mapping. Safe: `lead` is less than a page, within the mapping.
        return unsafe (UnsafeRawPointer(mapping + lead), lead)
    }

    deinit {
        // Unsafe: unmaps. Safe: the range `init` mapped (from `lead` bytes before `base`), once; spans and buffers of
        // it don't outlive `self` (theirs borrow it, and `buffer(_:)`'s callers promise).
        if let base = unsafe base { _ = unsafe munmap(UnsafeMutableRawPointer(mutating: base - lead), count + lead) }
    }

    /// The whole file. The span borrows `self`, which keeps the mapping alive.
    @inlinable
    public var bytes: RawSpan {
        @_lifetime(borrow self)
        get {
            // Unsafe: reads the stored pointer. Safe: only compared with `nil` here.
            guard let base = unsafe base else { return RawSpan() }
            // Unsafe: a span over raw memory, its lifetime set by hand. Safe: the mapping's `count` bytes, which live
            // as long as `self`, which the span borrows.
            let span = unsafe RawSpan(_unsafeStart: base, byteCount: count)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    /// The bytes in `range`, at an address that stays valid as long as `self` is alive: for work that outlives a
    /// borrow of ``bytes`` (a decode loop across suspension points, another task). The caller keeps `self` alive
    /// while it uses the buffer.
    ///
    /// - Returns: A buffer over `range`; empty (with a `nil` base) for an empty file.
    /// - Precondition: `range` lies within `0...count`.
    @inlinable
    public func buffer(_ range: Range<Int>) -> UnsafeRawBufferPointer {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "a range outside the mapping")
        // Unsafe: an empty buffer. Safe: no memory.
        guard let base = unsafe base else { return unsafe UnsafeRawBufferPointer(start: nil, count: 0) }
        // Unsafe: a buffer into the mapping. Safe: within it (checked above); valid while `self` lives (the caller's
        // promise).
        return unsafe UnsafeRawBufferPointer(start: base + range.lowerBound, count: range.count)
    }

    /// Asks the kernel to read `range` in ahead of use, without waiting (`MADV_WILLNEED`): a reader of a cold file keeps
    /// a window paged in ahead of itself rather than stalling on each page's fault (a solid RAR stream decoded on one
    /// thread: 1.6 s → 1.05 s cold, Disk/RESULTS.md 2026-12-10). Advice only: nothing is read here, nothing fails.
    ///
    /// - Precondition: `range` lies within `0...count`.
    public func willNeed(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "a range outside the mapping")
        guard let base = unsafe base, !range.isEmpty else { return }
        // From the page holding the range's start (`madvise` takes page-aligned addresses); the mapping itself starts
        // `lead` bytes before `base`, on a page boundary.
        let page = Int(getpagesize())
        let first = (lead + range.lowerBound) & ~(page - 1)
        Sys.countOther()
        // Unsafe: advice on part of the mapping. Safe: from a page boundary within the mapping (`first` <= `lead +
        // range.lowerBound`) to the range's end, inside it; advice changes no contents.
        _ = unsafe madvise(UnsafeMutableRawPointer(mutating: base - lead + first), lead + range.upperBound - first, MADV_WILLNEED)
    }
}

public extension MappedFile {
    /// A sequential reader's read-ahead: keeps ``window`` bytes asked for (``MappedFile/willNeed(_:)``) ahead of where
    /// it reads in a cold mapping, so a decoder on one thread doesn't stall on each page's fault (NativeRar's solid
    /// streams: 1.6 s → 1.05–1.35 s cold, Disk/RESULTS.md 2026-12-10).
    ///
    /// The first call in a file asks for a window from the position, within the run (the bytes the reader will read
    /// from here: a piece of the file); later calls ask for nothing until the reader is within half a window of what
    /// was asked for, then for the next stretch from there. Runs shorter than ``minimumRun`` aren't asked for (small
    /// files are read soon enough). It holds the file it last advised: a call with another starts over there.
    ///
    /// ```swift
    /// var readAhead = MappedFile.ReadAhead()
    /// readAhead.advance(volume, from: offset, to: piece.upperBound)   // before each slice given to the decoder
    /// ```
    struct ReadAhead: Sendable {
        /// Bytes kept asked for ahead of the reader.
        public let window: Int
        /// The shortest run asked for at all.
        public let minimumRun: Int
        /// The file last advised (`nil`: none since ``reset()``).
        @export(implementation) var file: MappedFile?
        /// The end of what was asked for in it.
        @export(implementation) var end = 0

        /// A read-ahead of `window` bytes, for runs of at least `minimumRun`.
        ///
        /// - Precondition: `window` is positive and `minimumRun` isn't negative.
        @inlinable
        public init(window: Int = 32 << 20, minimumRun: Int = 1 << 20) {
            precondition(window > 0 && minimumRun >= 0, "a read-ahead needs a positive window")
            self.window = window
            self.minimumRun = minimumRun
        }

        /// The reader is at `position` in `file` and will read on to `end` (the run: the rest of the piece it reads):
        /// asks for what ``step(sameFile:from:to:)`` says.
        ///
        /// - Precondition: `position...end` lies within `0...file.count`.
        @inlinable
        public mutating func advance(_ file: MappedFile, from position: Int, to end: Int) {
            guard let range = step(sameFile: file === self.file, from: position, to: end) else { return }
            self.file = file
            file.willNeed(range)
        }

        /// Forgets the file it holds (a reader done with its input, or about to read elsewhere).
        @inlinable
        public mutating func reset() {
            file = nil
            end = 0
        }

        /// The end of what was last asked for (0 after ``reset()``).
        package var advisedEnd: Int { end }

        /// The read-ahead's rule, without the advice: the range to ask for with the reader at `position` and its run
        /// ending at `runEnd`, in the file it holds (`sameFile`) or another, or `nil` for nothing; the state moves on
        /// when there's a range.
        @inlinable
        package mutating func step(sameFile: Bool, from position: Int, to runEnd: Int) -> Range<Int>? {
            let from: Int
            if sameFile, position < end {
                // Still more than half a window asked for ahead: nothing yet.
                guard end - position < window / 2 else { return nil }
                from = end
            } else {
                // A new file, or past what was asked for: a long enough run only.
                guard runEnd - position >= minimumRun else { return nil }
                from = position
            }
            let to = min(runEnd, position + window)
            guard to > from else { return nil }
            end = to
            return from..<to
        }
    }
}

/// One file written at a path of the caller's choosing, outside any ``Destination``: a decrypted or converted stream.
/// Closed on deinit.
///
/// ```swift
/// let output = try OutputFile(FilePath("/tmp/payload.aar"), replacing: false)
/// try output.write(segment, at: offset)     // any order, from one task at a time per range
/// try output.close()                         // the end of its use, and close's error if any
/// ```
///
/// The path is the caller's own: links in it are followed, as `open` follows them. (Entries of an archive go through
/// a ``Destination``, which follows none.) Destroying it unclosed still closes it, but Disk's descriptor audit counts
/// that as a lifetime bug.
public final class OutputFile: Sendable {
    private let slot: DescriptorSlot
    /// The descriptor (-1 after ``close()``: writes then fail with `EBADF`).
    private var descriptor: Int32 { slot.descriptor }
    /// Where the file is.
    public let path: FilePath

    /// Creates the file.
    ///
    /// - Parameters:
    ///   - path: Where (the caller's path: links in it are followed, as `open` follows them).
    ///   - replacing: Whether an existing file is truncated and written over (otherwise it's an error:
    ///     ``DiskError/exists(_:)``).
    ///   - mode: Its permissions, before the umask.
    public init(_ path: FilePath, replacing: Bool, mode: FilePermissions = [.ownerReadWrite, .groupRead, .otherRead]) throws(DiskError) {
        let flags = O_WRONLY | O_CREAT | O_CLOEXEC | (replacing ? O_TRUNC : O_EXCL)
        // Unsafe: `withPlatformString`'s C string passed to `open`. Safe: valid for the call.
        let descriptor = unsafe path.withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, flags, mode.rawValue) }
        guard descriptor >= 0 else { throw .system("open", path: path.string, code: errno) }
        slot = DescriptorSlot(OwnedDescriptor(adopting: descriptor, kind: .outputFile))
        self.path = path
    }

    /// Closes the file: the end of its use. Safe to call more than once (later calls do nothing).
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` with `close`'s error (on some file systems the first report of a
    ///   failed write). The descriptor is released either way.
    public func close() throws(DiskError) {
        let code = slot.closeChecked()
        guard code == 0 else { throw .system("close", path: path.string, code: code) }
    }

    /// Writes all of `bytes` at `offset`, with as many positioned writes as it takes. Ranges that don't overlap can be
    /// written from several tasks at once (the kernel serializes writes to one file, so that gains nothing).
    public func write(_ bytes: RawSpan, at offset: Int) throws(DiskError) {
        try bytes.withUnsafeBytes { buffer throws(DiskError) in
            guard let base = buffer.baseAddress else { return }
            do throws(DiskError) {
                // Unsafe: the span's bytes, as a pointer, to `pwrite`. Safe: `buffer.count` bytes, valid inside this
                // closure, which the calls don't outlive.
                try unsafe FileIO.writeFully(descriptor, base, count: buffer.count, at: offset, path: .none)
            } catch {
                // The path, made only now that something failed.
                if case let .system(operation, _, code) = error { throw .system(operation, path: path.string, code) }
                throw error
            }
        }
    }

    /// Sets the file's size to `size` bytes: what's past it is dropped; a file shorter than that grows, with zeros.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` with `ftruncate`'s error (`EBADF` after ``close()``, `EINVAL` for a
    ///   negative size).
    public func truncate(to size: Int) throws(DiskError) {
        guard Sys.ftruncate(descriptor, size) == 0 else { throw .system("ftruncate", path: path.string, code: errno) }
    }
}

public extension Destination {
    /// Whether the destination's volume tells names apart by case (APFS volumes usually don't): a client that plans
    /// two entries whose names differ only in case needs to know they're one item.
    var isCaseSensitive: Bool {
        #if canImport(Darwin)
        fpathconf(root, _PC_CASE_SENSITIVE) == 1
        #else
        // Linux: vfat and exFAT fold case; the rest (ext4's and others' casefolding directories aside) don't.
        VolumeKind(root) != .fat
        #endif
    }
}
