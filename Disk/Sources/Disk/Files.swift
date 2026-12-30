import Bytes
import Synchronization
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
    /// The file, kept open for ``willNeed(_:)`` (`F_RDADVISE` takes a descriptor); -1 when it isn't: a range of a file, a
    /// private copy, a file too small to ask for, one past ``keptDescriptorLimit``, or Linux.
    private let descriptor: Int32
    /// What this mapping's readers have asked for (``readAhead(at:within:)``).
    private let asked = AskedStretches()

    #if canImport(Darwin)
    /// Descriptors that mappings keep in this process, and the most they may: of a set of thousands of volumes, the first
    /// keep theirs, and the rest ask through the mapping.
    private static let keptDescriptors = Atomic<Int>(0)
    private static let keptDescriptorLimit = 64
    #endif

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
        // Closed as soon as the file is mapped, unless the mapping keeps the descriptor (below).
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
        unsafe self.init(
            base: base, count: count, lead: lead, isPrivateCopy: copy >= 0, descriptor: copy < 0 ? Self.keep(file, count: count) : -1
        )
    }

    /// Maps all of `file`, which stays open and its owner's, and keeps a descriptor of its own to read ahead with (``readAhead(at:within:)``): for a reader that
    /// would rather have a mapping than read, but opened the file already.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` with `mmap`'s error, `ENOTSUP` for a split file; ``DiskError/endOfFile(_:)`` if the file has shrunk since it was opened.
    public convenience init(readingAheadIn file: InputFile) throws(DiskError) {
        guard !file.isSplit else { throw .system("mmap", path: file.path.string, .notSupported) }
        let (base, lead): (UnsafeRawPointer?, Int)
        do throws(Errno) {
            // Unsafe: the mapping's address. Safe: handed straight to `self.init`, which owns it.
            unsafe (base, lead) = try Self.map(file.descriptorForMapping, range: 0..<file.count, access: .random)
        } catch {
            throw .system("mmap", path: file.path.string, error)
        }
        // Unsafe: the mapping just made, `count` bytes after `lead`. Safe: owned from here by `self`.
        unsafe self.init(base: base, count: file.count, lead: lead, descriptor: Self.keep(file, count: file.count, isShared: true))
        try Self.checkLength(of: file, atLeast: file.count)
    }

    /// Checks, after mapping `file`, that it still had the bytes mapped: one cut short since it was opened has pages in its mapping that fault (`SIGBUS`), on APFS too,
    /// which keeps only what was there when it was mapped.
    static func checkLength(of file: InputFile, atLeast count: Int) throws(DiskError) {
        var info = stat()
        guard Sys.fstat(file.descriptorForMapping, &info) == 0 else { throw .system("stat", path: file.path.string, code: errno) }
        guard info.st_size >= count else { throw .endOfFile(file.path.string) }
    }

    /// `file`'s descriptor (or a second one, of a file that's `isShared`), for the mapping to keep and close with itself; -1 when it isn't worth one, or enough are
    /// kept.
    private static func keep(_ file: InputFile, count: Int, isShared: Bool = false) -> Int32 {
        #if canImport(Darwin)
        guard count >= AskedStretches.minimumRun else { return -1 }
        guard keptDescriptors.add(1, ordering: .relaxed).newValue <= keptDescriptorLimit else {
            keptDescriptors.subtract(1, ordering: .relaxed)
            return -1
        }
        guard isShared else { return file.releaseDescriptor() }
        let descriptor = Sys.duplicate(file.descriptorForMapping)
        if descriptor < 0 { keptDescriptors.subtract(1, ordering: .relaxed) }
        return descriptor
        #else
        // Linux's `madvise(MADV_WILLNEED)` starts the reads and returns: a descriptor would add nothing.
        return -1
        #endif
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

    /// The bytes in `range` of several parts, copied into memory of their own (``MappedParts/mapped(_:)``): read and kept
    /// as any mapping is.
    ///
    /// - Throws: `mmap`'s `Errno`.
    /// - Precondition: `range` isn't empty, and is within the parts.
    convenience init(copying range: Range<Int>, of parts: MappedParts) throws(Errno) {
        precondition(!range.isEmpty, "nothing to copy")
        Sys.countOther()
        // Unsafe: `mmap` returns a raw pointer. Safe: a private anonymous mapping of `range.count` bytes, which no one
        // else has; unmapped by `deinit`, once it's `self`'s.
        let mapping = unsafe mmap(nil, range.count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard unsafe mapping != MAP_FAILED, let mapping = unsafe mapping else { throw Errno(rawValue: errno) }
        // Unsafe: an output span over the mapping. Safe: exactly its bytes, written here, before anyone reads them.
        _ = unsafe UnsafeMutableRawBufferPointer(start: mapping, count: range.count).withOutputRawSpan { parts.copyBytes(range, into: &$0) }
        // Unsafe: the mapping just filled. Safe: owned from here by `self`, and never written again.
        unsafe self.init(base: UnsafeRawPointer(mapping), count: range.count, lead: 0, isPrivateCopy: true)
    }

    /// Takes ownership of a mapping: `count` bytes at `base`, mapped from `lead` bytes before it.
    @unsafe
    private init(base: UnsafeRawPointer?, count: Int, lead: Int, isPrivateCopy: Bool = false, descriptor: Int32 = -1) {
        // Unsafe: stores the pointer. Safe: the caller's mapping, valid until `deinit` unmaps it.
        unsafe self.base = base
        self.count = unsafe base == nil ? 0 : count
        self.lead = lead
        self.isPrivateCopy = isPrivateCopy
        self.descriptor = descriptor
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
        #if canImport(Darwin)
        if descriptor >= 0 {
            Self.keptDescriptors.subtract(1, ordering: .relaxed)
            Sys.close(descriptor)
        }
        #endif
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

    /// Asks the kernel to read `range` in ahead of use: a reader of a cold file whose pages come one fault at a time gets
    /// about 500 MB/s, whatever the disk gives. Advice only: nothing fails. A sequential reader asks a stretch at a time
    /// (``readAhead(at:within:)``, ``ReadAhead``).
    ///
    /// `F_RDADVISE` on the file's descriptor where the mapping keeps it, which starts the reads and returns (146 MB: 5 ms);
    /// else `madvise(MADV_WILLNEED)`, which on macOS returns only as the last ones finish (53 ms: Disk/RESULTS.md,
    /// 2026-12-22).
    ///
    /// - Precondition: `range` lies within `0...count`.
    public func willNeed(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "a range outside the mapping")
        guard let base = unsafe base, !range.isEmpty else { return }
        #if canImport(Darwin)
        if descriptor >= 0, advise(range) { return }
        #endif
        // From the page holding the range's start (`madvise` takes page-aligned addresses); the mapping itself starts
        // `lead` bytes before `base`, on a page boundary.
        let page = Int(getpagesize())
        let first = (lead + range.lowerBound) & ~(page - 1)
        Sys.countOther()
        // Unsafe: advice on part of the mapping. Safe: from a page boundary within the mapping (`first` <= `lead +
        // range.lowerBound`) to the range's end, inside it; advice changes no contents.
        _ = unsafe madvise(UnsafeMutableRawPointer(mutating: base - lead + first), lead + range.upperBound - first, MADV_WILLNEED)
    }

    #if canImport(Darwin)
    /// Asks for `range` through the kept descriptor.
    ///
    /// - Returns: `false` when the file system doesn't take such advice.
    private func advise(_ range: Range<Int>) -> Bool {
        var from = range.lowerBound
        while from < range.upperBound {
            // The count is an `int`.
            let count = min(range.upperBound - from, 1 << 30)
            var advice = radvisory(ra_offset: off_t(from), ra_count: Int32(count))
            Sys.countOther()
            // Unsafe: `fcntl` reads through a pointer to `advice`. Safe: a local `radvisory`, the type the command takes.
            guard unsafe fcntl(descriptor, F_RDADVISE, &advice) == 0 else { return false }
            from += count
        }
        return true
    }
    #endif

    /// The read-ahead every reader of this mapping shares: asks for the stretches of the file (16 MiB each, by their place in
    /// it) that hold `position` and what follows, unless some reader has, so 16 to 80 MiB are on their way wherever anyone
    /// reads. Many readers of neighbouring entries, or of one stream's parts, ask once between them.
    ///
    /// - Parameters:
    ///   - position: Where the caller reads next.
    ///   - range: What's asked for lies within it: the bytes this reader goes on to read (an entry's), or, for one of
    ///     several that read nearly all of the file between them, all of it. Under 1 MiB from `position` on, nothing is.
    /// - Returns: Where in `range` to call again: nothing changes before (``ReadAhead`` keeps it).
    /// - Precondition: `position` is in `range`, or its end; `range` lies within `0...count`.
    public func readAhead(at position: Int, within range: Range<Int>) -> Int {
        let (stretches, next) = asked.step(at: position, within: range)
        if let stretches { willNeed(stretches) }
        return next
    }

    /// Calls `body` with the bytes in `range`, in order, in pieces that end where the read-ahead has to ask again: a pass
    /// over all of an entry before anything else reads it (a checksum, an authentication code). One piece when it's short.
    ///
    /// - Parameter readsWhole: As ``ReadAhead/readsWhole``.
    /// - Precondition: `range` lies within `0...count`.
    @inlinable
    public func forEachPiece<E: Error>(in range: Range<Int>, readsWhole: Bool = false, _ body: (RawSpan) throws(E) -> Void) throws(E) {
        var position = range.lowerBound
        while position < range.upperBound {
            let next = min(readAhead(at: position, within: readsWhole ? 0..<count : range), range.upperBound)
            try body(bytes.extracting(position..<next))
            position = next
        }
    }
}

public extension MappedFile {
    /// One sequential reader's place in the read-ahead (``MappedFile/readAhead(at:within:)``): when it has to ask again. A
    /// comparison or two for each piece it reads; it holds the file it reads, and moves to another's by itself.
    ///
    /// ```swift
    /// var readAhead = MappedFile.ReadAhead()
    /// readAhead.advance(volume, from: offset, to: piece.upperBound)   // before each slice given to the decoder
    /// ```
    struct ReadAhead: Sendable {
        /// Whether this reader and those beside it read nearly all of each file: they ask for the file's stretches, whatever
        /// the size of the pieces each reads. Otherwise only for what this one says it reads, in pieces of 1 MiB and more.
        public let readsWhole: Bool
        /// The file being read (`nil` before the first, and after ``reset()``).
        @export(implementation) var file: MappedFile?
        /// Nothing to ask for from `from` up to `next`.
        @export(implementation) var from = 0
        @export(implementation) var next = 0
        /// What's asked for lies within it.
        @export(implementation) var range = 0..<0

        @inlinable
        public init(readsWhole: Bool = false) {
            self.readsWhole = readsWhole
        }

        /// A reader about to read `range` of `file` from its start: asks for what it needs first.
        ///
        /// - Precondition: `range` lies within `0...file.count`.
        @inlinable
        public init(_ file: MappedFile, _ range: Range<Int>, readsWhole: Bool = false) {
            self.init(readsWhole: readsWhole)
            move(to: range.lowerBound, end: range.upperBound, in: file)
        }

        /// The reader is at `position` in `file` and will read on to `end` (the rest of the piece it reads).
        ///
        /// - Precondition: `position...end` lies within `0...file.count`.
        @inlinable
        public mutating func advance(_ file: MappedFile, from position: Int, to end: Int) {
            if position < next, position >= from, file === self.file { return }
            move(to: position, end: end, in: file)
        }

        /// The reader is at `position`, further on in the piece it last named.
        @inlinable
        public mutating func advance(to position: Int) {
            if position < next { return }
            ask(at: position)
        }

        /// ``advance(_:from:to:)`` for a reader at `position` in several files' bytes, that reads on to `end`.
        ///
        /// - Precondition: `position...end` lies within `0...parts.count`.
        public mutating func advance(_ parts: MappedParts, from position: Int, to end: Int) {
            let run = parts.run(at: position..<end)
            let from = run.range.lowerBound
            if from < next, from >= self.from, run.file === file { return }
            move(to: from, end: run.range.upperBound, in: run.file)
            // What follows in the next files, this one's last bytes being near.
            parts.readAhead(position + run.range.count, to: end, from: position, readsWhole: readsWhole)
        }

        /// Forgets the file (a reader done with its input).
        @inlinable
        public mutating func reset() {
            file = nil
            from = 0
            next = 0
            range = 0..<0
        }

        @usableFromInline
        mutating func move(to position: Int, end: Int, in file: MappedFile) {
            if file !== self.file { self.file = file }
            range = readsWhole ? 0..<file.count : position..<end
            from = position
            next = file.readAhead(at: position, within: range)
        }

        @usableFromInline
        mutating func ask(at position: Int) {
            guard let file, position < range.upperBound else { return }
            next = file.readAhead(at: position, within: range)
        }

        /// Where it asks next, for tests.
        package var nextPosition: Int { next }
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
