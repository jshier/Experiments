public import Bytes
import BytesAsync
#if canImport(Darwin)
import CoreFoundation
import Darwin
#elseif canImport(Glibc)
import Foundation // names' Unicode normalization forms (Core Foundation's, on Darwin)
import Glibc
#endif

/// What to do when something is already where an entry goes.
public enum ExistingItemPolicy: Sendable, Hashable {
    /// Fail with ``DiskError/exists(_:)`` (the default: `open` with `O_EXCL`, no check beforehand).
    case fail
    /// Remove it and make the entry. A directory is never removed (a file where one is fails); an existing directory
    /// is reused for a directory entry whatever the policy.
    case replace
    /// Keep it and skip the entry (counted in ``ExtractionReport/skipped``).
    case skip
}

/// How an entry's permissions are applied.
public enum PermissionPolicy: Sendable, Hashable {
    /// The archived mode less the process's umask (read with ``Umask/current``, never set), as `tar` and `cp` apply it.
    case umask
    /// The archived mode exactly, as `aa extract` and `xip --expand` restore it.
    case exact
}

/// Which symbolic links are made.
public enum SymbolicLinkPolicy: Sendable, Hashable {
    /// Any target (a link is only a name: nothing is ever written through one, see ``Destination``).
    case anyTarget
    /// Only targets that stay inside the destination, resolved lexically from the link's directory: no absolute
    /// targets, and no `..` that climbs above the destination. Others fail with ``DiskError/refused(_:)``.
    case withinDestination
}

/// How directories are named in the calls that make their contents.
public enum DirectoryResolution: Sendable, Hashable {
    /// Paths from the destination's descriptor, every call with `O_NOFOLLOW_ANY` and `O_RESOLVE_BENEATH` (the
    /// default: fewer calls; see Disk/RESULTS.md).
    case paths
    /// Each directory opened once (`O_NOFOLLOW`) and its contents made relative to its descriptor: one component per
    /// call, at the cost of an `open` per directory and a descriptor each (falling back to paths at the limit).
    case descriptors
}

/// How a ``Destination`` makes entries.
public struct DestinationOptions: Sendable, Hashable {
    public init() {}

    public var existingItems = ExistingItemPolicy.fail
    public var permissions = PermissionPolicy.umask
    /// Keep setuid, setgid, and sticky bits (stripped by default).
    public var keepsSpecialBits = false
    /// Restore owners and groups: only when running as root, otherwise ignored.
    public var restoresOwnership = false
    /// Restore BSD flags (`UF_HIDDEN`, `UF_IMMUTABLE`, …; `SF_` flags only as root).
    var restoresFlags = true
    /// Make character and block devices (as root; otherwise they're skipped and counted). Off: refused.
    public var allowsDevices = false
    public var symbolicLinks = SymbolicLinkPolicy.anyTarget
    /// The quarantine attribute every entry gets (`Quarantine(copyingFrom: archive)`), or `nil`.
    public var quarantine: Quarantine?
    /// Whether the destination directory itself gets ``quarantine`` (`aa extract` does for an `.aar`, not an `.aea`).
    public var quarantinesDestination = false
    public var directoryResolution = DirectoryResolution.paths
    /// Ask the kernel to keep every path beneath the destination (`O_RESOLVE_BENEATH`, `AT_RESOLVE_BENEATH`), on top of
    /// ``EntryPath``'s checks and `O_NOFOLLOW_ANY`. On by default; measured free (Disk/RESULTS.md).
    package var resolvesBeneath = true
}

/// A special file's kind.
public enum SpecialFileKind: Sendable, Hashable {
    case fifo
    case characterDevice(UInt64)
    case blockDevice(UInt64)
}

/// A directory that entries are written into, opened once: every entry is made relative to its descriptor.
///
/// ## Security
///
/// - Entry paths are ``EntryPath``s: relative, canonical, no `..`.
/// - Every call that resolves a path refuses symbolic links anywhere in it (`O_NOFOLLOW_ANY`,
///   `AT_SYMLINK_NOFOLLOW_ANY`, `FSOPT_NOFOLLOW_ANY`) and asks the kernel to stay beneath the destination
///   (`O_RESOLVE_BENEATH`). Calls that take no flags (`mkdirat`, `symlinkat`, `mkfifoat`) get a parent directory
///   opened that way, or one this destination made or checked (`fstatat` without following links) before.
/// - Symbolic links are made after everything else, so nothing is written through one an archive made; files are
///   created with `O_EXCL`, so nothing is written through one that was there.
/// - Files are created owner-writable and get their final mode last (setting an extended attribute checks the file's
///   mode, not the descriptor); setuid, setgid, sticky, and owners are kept only when the options say so.
public final class Destination: Sendable {
    /// The destination's descriptor, until ``close()``.
    let rootSlot: DescriptorSlot
    /// The destination's descriptor (-1 after ``close()``: calls then fail with `EBADF`).
    public var root: Int32 { rootSlot.descriptor }
    /// Where it is (as given).
    public let path: FilePath
    public let options: DestinationOptions
    /// What ``beneath(_:)`` did to reach this folder: how many folders it made (itself, then those above it), and the modes of those
    /// that were there and that it lent their owner's permissions, by their paths' lengths.
    private let foldersMade: Int
    private let foldersLent: [(end: Int, mode: mode_t)]
    /// What the volume couldn't hold (``shortfalls``), one counter per ``VolumeShortfalls/Kind``: shared with
    /// destinations reopened from this one, so a caller sees what a client extracted into its directory.
    let shortfallCounters: RelaxedCounters
    /// Whether the volume stores APFS/HFS+ compression (`VOL_CAP_FMT_DECMPFS_COMPRESSION`; not exFAT or FAT): files
    /// are written plain where it doesn't.
    let compresses: Bool
    /// Whether the volume keeps extended attributes itself (`VOL_CAP_INT_EXTENDED_ATTR`). Where it doesn't (exFAT, FAT,
    /// some network volumes), macOS keeps them in an AppleDouble file beside each item, `._NAME`.
    let hasNativeExtendedAttributes: Bool
    /// Whether an item's device and inode stay its own (`VOL_CAP_FMT_PERSISTENTOBJECTIDS`: APFS, HFS+; not exFAT or FAT,
    /// whose inode numbers change after a file is written), so the passes after the writers can check that what they
    /// reopen by path is what was made there (``FileIdentities``). Where they don't, files have no other names either.
    let identifiesFiles: Bool
    /// The process's umask, read once without setting it (``Umask/current``): setting and restoring it raced between
    /// concurrent extractions (NativeAEA, 2026-11-19).
    let umask: mode_t
    let isRoot: Bool
    /// `O_RESOLVE_BENEATH` and `AT_RESOLVE_BENEATH` if the options ask.
    let openBeneath: Int32
    let atBeneath: Int32
    /// A staging directory's parent (empty if this isn't a staging destination), until ``close()``.
    let stagingParent: DescriptorSlot
    /// A staging directory's name in its parent.
    let stagingName: [UInt8]?
    /// A staging directory: its parent and its name there, to publish or discard.
    var staging: (parent: Int32, name: [UInt8])? {
        guard let stagingName else { return nil }
        return (stagingParent.descriptor, stagingName)
    }

    /// Opens `directory` (made, with its parents, if it isn't there) as a destination.
    ///
    /// - Parameters:
    ///   - directory: The directory. Its own path may contain symbolic links (the caller chose it).
    ///   - options: How entries are made.
    /// - Throws: ``DiskError/system(_:path:_:)`` if it can't be made or opened.
    public convenience init(_ directory: FilePath, options: DestinationOptions = .init()) throws(DiskError) {
        try Self.makeDirectories(directory)
        // Unsafe: `withPlatformString`'s C string to `openat`. Safe: NUL-terminated and valid inside the closure, which
        // the call returns within.
        let root = unsafe directory.withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard root >= 0 else { throw .system("open", path: directory.string, code: errno) }
        try self.init(root: root, path: directory, options: options, staging: nil)
    }

    private init(root: Int32, path: FilePath, options: DestinationOptions, staging: (parent: Int32, name: [UInt8])?) throws(DiskError) {
        rootSlot = DescriptorSlot(OwnedDescriptor(adopting: root, kind: .destination))
        stagingParent = if let staging { DescriptorSlot(OwnedDescriptor(adopting: staging.parent, kind: .stagingParent)) }
        else { DescriptorSlot(empty: .stagingParent) }
        stagingName = staging?.name
        shortfallCounters = RelaxedCounters(count: VolumeShortfalls.Kind.allCases.count)
        #if canImport(Darwin)
        // Unknown capabilities (the call failed): assumed present, as before they were read.
        let capabilities = Sys.volumeCapabilities(root)
        compresses = capabilities.map { $0.format & UInt32(VOL_CAP_FMT_DECMPFS_COMPRESSION) != 0 } ?? true
        hasNativeExtendedAttributes = capabilities.map { $0.interfaces & UInt32(VOL_CAP_INT_EXTENDED_ATTR) != 0 } ?? true
        identifiesFiles = capabilities.map { $0.format & UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS) != 0 } ?? false
        #else
        // Linux: no `decmpfs` (files plain); "native" attributes, so no AppleDouble `._` files are written beside
        // entries (Darwin's attributes are refused and counted instead); inode numbers that stay with a file on the
        // local file systems `VolumeKind` lists, not vfat's and exFAT's (made up as files are seen).
        compresses = false
        hasNativeExtendedAttributes = true
        identifiesFiles = VolumeKind(root) == .local
        #endif
        self.path = path
        self.options = options
        foldersMade = 0
        foldersLent = []
        umask = Umask.current
        isRoot = geteuid() == 0
        openBeneath = options.resolvesBeneath ? O_RESOLVE_BENEATH : 0
        atBeneath = options.resolvesBeneath ? AT_RESOLVE_BENEATH : 0
        if options.quarantinesDestination, let quarantine = options.quarantine {
            do {
                if let code = quarantine.apply(root) { try quarantineFailed(code, path: .none) }
            } catch {
                // A staging directory just made for this destination is removed with it (empty: nothing is in it yet).
                if let staging {
                    // Unsafe: `CString.with`'s NUL-terminated copy of the name to `unlinkat`. Safe: valid inside the body.
                    _ = unsafe CString.with(staging.name.span.bytes) { unsafe Sys.unlinkat(staging.parent, $0, AT_REMOVEDIR) }
                }
                // Every property is set, so `deinit` runs after this throw: the slots close once, here, and their
                // `deinit` then finds them empty. (Closing the raw descriptor here and again in `deinit` was the double
                // close the 2026-11-23 survey found.)
                close()
                // The quarantine's error names no item (it's the destination itself): name the destination.
                if case .system(let operation, path: _, let code) = error { throw .system(operation, path: path.string, code) }
                throw error
            }
        }
    }

    /// A copy of `original` on a descriptor of its own, with other options; see ``reopened(with:)``.
    private init(reopening original: Destination, root: Int32, options: DestinationOptions, foldersMade: Int = 0, foldersLent: [(end: Int, mode: mode_t)] = []) {
        self.foldersMade = foldersMade
        self.foldersLent = foldersLent
        rootSlot = DescriptorSlot(OwnedDescriptor(adopting: root, kind: .reopenedDestination))
        stagingParent = DescriptorSlot(empty: .stagingParent)
        stagingName = nil
        shortfallCounters = original.shortfallCounters
        compresses = original.compresses
        hasNativeExtendedAttributes = original.hasNativeExtendedAttributes
        identifiesFiles = original.identifiesFiles
        path = original.path
        self.options = options
        umask = original.umask
        isRoot = original.isRoot
        openBeneath = options.resolvesBeneath ? O_RESOLVE_BENEATH : 0
        atBeneath = options.resolvesBeneath ? AT_RESOLVE_BENEATH : 0
    }

    /// The same directory with other options: what a client that writes a format's entries (NativeAEA, NativeZip)
    /// makes of the destination its caller opened, to apply its format's policies (existing items, permissions,
    /// owners) to the directory the caller chose, a staging directory included.
    ///
    /// The directory isn't looked up again: the result has a duplicate of this destination's descriptor (one `fcntl`),
    /// so a rename or a link along its path since it was opened changes nothing. It doesn't own a staging directory
    /// (``publish(as:uniquing:)``, ``publishUnwrapped(as:)``, and ``discard()`` stay this one's), and it doesn't apply
    /// ``DestinationOptions/quarantinesDestination`` (the directory was this one's to quarantine when it was opened).
    ///
    /// Clients keep their caller's ``DestinationOptions/quarantine``: the caller's options say what everything
    /// extracted gets.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` if the descriptor can't be duplicated (the process is out of them).
    public func reopened(with options: DestinationOptions) throws(DiskError) -> Destination {
        let duplicate = Sys.duplicate(root)
        guard duplicate >= 0 else { throw .system("dup", path: path.string, code: errno) }
        return Destination(reopening: self, root: duplicate, options: options)
    }

    /// The folder at `path` beneath this destination, made if it isn't there (with its parents), as a destination with the same
    /// options: where one part of an archive made of several goes, each an extraction of its own (a package's payloads).
    ///
    /// The folder is opened beneath this one, following no link along `path`. Like a reopened destination's (``reopened(with:)``),
    /// its shortfalls count here, and it owns no staging directory.
    ///
    /// End its use with ``finish(_:at:removingUnused:)``: a folder that was there without its owner's permissions is lent them here, for
    /// what goes in it, until then.
    ///
    /// - Throws: ``DiskError/system(_:path:_:)`` if it can't be made or opened (`ENOTDIR` or `ELOOP`: a file or a link is there).
    public func beneath(_ path: EntryPath) throws(DiskError) -> Destination {
        guard !path.isRoot else { return try reopened(with: options) }
        let bytes = path.bytes
        var foldersMade = 0
        var foldersLent: [(end: Int, mode: mode_t)] = []
        var opened = false
        defer { if !opened { restore(foldersLent, along: path) } }
        for end in 1...bytes.byteCount where end == bytes.byteCount || bytes.byte(at: end) == 0x2F {
            let folder = try EntryPath(validating: bytes.extracting(0..<end))
            // Unsafe: `CString.with` hands the body a pointer, which goes to `makeDirectory` and into a `PathRef`. Safe: its
            // NUL-terminated copy of the folder's path, valid inside the body, which keeps nothing.
            let outcome = try unsafe CString.with(folder.bytes) { name throws(DiskError) in
                try unsafe makeDirectory(root, name, mode: 0o755, path: PathRef(cString: name))
            }
            // Made here: finished as an extraction finishes a folder no entry describes (the quarantine).
            switch outcome {
            case .made:
                foldersMade += 1
                try finishDirectory(folder, metadata: EntryMetadata())
            case let .lent(mode): foldersLent.append((end, mode))
            case .existed: break
            }
        }
        let descriptor = unsafe CString.with(bytes) { name in
            // Unsafe: `name` to `openat`. Safe: `CString.with`'s NUL-terminated copy of the path, valid inside the body.
            unsafe Sys.openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath)
        }
        guard descriptor >= 0 else { throw .system("open", path: path.description, code: errno) }
        opened = true
        return Destination(reopening: self, root: descriptor, options: options, foldersMade: foldersMade, foldersLent: foldersLent)
    }

    /// Closes `folder`, the destination ``beneath(_:)`` made of `path`, and puts back the modes of folders it lent permissions to (one
    /// given another mode since keeps that).
    ///
    /// - Parameter removingUnused: Remove the folders it made that hold nothing: an extraction into it found nothing to extract.
    ///   Folders that were there, or that hold anything, stay.
    public func finish(_ folder: Destination, at path: EntryPath, removingUnused: Bool = false) {
        folder.close()
        defer { restore(folder.foldersLent, along: path) }
        guard removingUnused else { return }
        let bytes = path.bytes
        var end = bytes.byteCount
        for _ in 0..<folder.foldersMade {
            let removed = unsafe CString.with(bytes.extracting(0..<end)) { name in
                // Unsafe: `name` to `unlinkat`. Safe: `CString.with`'s NUL-terminated copy of the path, valid inside the body.
                unsafe Sys.unlinkat(root, name, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0
            }
            guard removed else { return }
            while end > 0, bytes.byte(at: end - 1) != 0x2F { end -= 1 }
            end = max(0, end - 1)
        }
    }

    /// Puts back the modes lent to folders along `path`, the deepest first.
    private func restore(_ lent: [(end: Int, mode: mode_t)], along path: EntryPath) {
        for (end, mode) in lent.reversed() {
            // Unsafe: `name` to `fstatat` (which fills a local) and `fchmodat`. Safe: `CString.with`'s NUL-terminated copy of the
            // folder's path, valid inside the body.
            unsafe CString.with(path.bytes.extracting(0..<end)) { name in
                var info = stat()
                guard unsafe Sys.fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_mode & 0o7777 == mode | 0o700 else { return }
                _ = unsafe Sys.fchmodat(root, name, mode, AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
                Sys.countOther()
            }
        }
    }

    /// Whether `first` and `second` are one folder beneath this destination, as the volume compares names (its case, its
    /// normalization): `false` when either isn't there.
    public func isSameFolder(_ first: EntryPath, _ second: EntryPath) -> Bool {
        func identity(_ path: EntryPath) -> (device: dev_t, inode: ino_t)? {
            var info = stat()
            // Unsafe: `name` to `fstatat`, which fills `info`. Safe: `CString.with`'s NUL-terminated copy, valid inside the body.
            let result = unsafe CString.with(path.bytes) { unsafe Sys.fstatat(root, $0, &info, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) }
            return result == 0 && info.st_mode & S_IFMT == S_IFDIR ? (info.st_dev, info.st_ino) : nil
        }
        guard let first = identity(first), let second = identity(second) else { return false }
        return first == second
    }

    /// What this destination (and those reopened from it) made differently, or didn't make, because the volume can't
    /// hold it: none of it a failure. See ``VolumeShortfalls``.
    public var shortfalls: VolumeShortfalls {
        VolumeShortfalls(counters: shortfallCounters)
    }

    /// Counts one item that fell short.
    @inline(__always)
    func countShortfall(_ kind: VolumeShortfalls.Kind) {
        shortfallCounters.add(at: kind.rawValue)
    }

    /// Sets the options' quarantine (if any) on an open item. A volume that can't hold it (`ENOTSUP`, `EOPNOTSUPP`)
    /// counts the item in ``VolumeShortfalls/unquarantinedItems`` instead of failing it; any other error throws.
    @inline(__always)
    func quarantine(_ descriptor: Int32, path: PathRef) throws(DiskError) {
        guard let quarantine = options.quarantine else { return }
        if let code = quarantine.apply(descriptor) { try quarantineFailed(code, path: path) }
    }

    /// A failed quarantine: counted if the volume doesn't support it, thrown otherwise.
    func quarantineFailed(_ code: Int32, path: PathRef) throws(DiskError) {
        if Self.isUnsupported(code) {
            countShortfall(.unquarantined)
            return
        }
        throw .system("setxattr quarantine", path: path, code: code)
    }

    /// Closes the destination's descriptors: the end of its use. Call it when the last entry is written (or after
    /// ``publish(as:uniquing:)``, ``publishUnwrapped(as:)``, or ``discard()``, which call it), not later: descriptors
    /// are a limited resource, and one held open keeps its directory's vnode busy. Calls after this fail with
    /// ``DiskError/system(_:path:_:)`` (`EBADF`). Safe to call more than once and from any thread.
    ///
    /// A destination destroyed without it still closes its descriptors, but Disk's descriptor audit counts each one as
    /// a lifetime bug (tests require none).
    public func close() {
        rootSlot.close()
        stagingParent.close()
    }

    /// `mkdir -p`: the directory and its missing parents (following links in it: the caller's own path). The whole path
    /// first, so a directory whose parents exist (the usual case) is one call; the parents are made, nearest last, only
    /// when that call finds one missing (`ENOENT`). (A `mkdirat` per component cost one call per level: 7 of a 32 KB
    /// file's 14.)
    static func makeDirectories(_ directory: FilePath) throws(DiskError) {
        // Unsafe: `withPlatformString`'s C string to `mkdirat`. Safe: NUL-terminated and valid inside the closure,
        // which the call returns within.
        let result = unsafe directory.withPlatformString { unsafe Sys.mkdirat(AT_FDCWD, $0, 0o755) }
        let code = result == 0 ? 0 : errno
        if code == 0 || code == EEXIST { return }
        let parent = directory.removingLastComponent()
        guard code == ENOENT, parent != directory, !parent.isEmpty else { throw .system("mkdir", path: directory.string, code: code) }
        try makeDirectories(parent)
        // Unsafe: as above.
        let retried = unsafe directory.withPlatformString { unsafe Sys.mkdirat(AT_FDCWD, $0, 0o755) }
        if retried != 0, errno != EEXIST { throw .system("mkdir", path: directory.string, code: errno) }
    }

    // MARK: Staging

    /// A hidden staging directory beside `final` (`.NAME.partial-HOST.PID.START.RANDOM` in its parent: see
    /// ``sweepAbandoned(in:)``), for extracting where nothing
    /// is visible until ``publish(as:uniquing:)`` renames it into place: what an app shows the user only when complete.
    ///
    /// - Parameters:
    ///   - final: Where the result will go (its parent must exist).
    ///   - options: How entries are made.
    public static func staging(for final: FilePath, options: DestinationOptions = .init()) throws(DiskError) -> Destination {
        // A bare name's parent is the working directory (`removingLastComponent` leaves an empty path, which no call opens).
        let parentPath = final.components.count == 1 && final.root == nil ? FilePath(".") : final.removingLastComponent()
        // Unsafe: `withPlatformString`'s C string to `openat`. Safe: NUL-terminated and valid inside the closure, which
        // the call returns within.
        let parent = unsafe parentPath.withPlatformString { unsafe Sys.openat(AT_FDCWD, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard parent >= 0 else { throw .system("open", path: parentPath.string, code: errno) }
        let base = final.lastComponent?.string ?? "Extracted"
        for _ in 0..<64 {
            let name = StagingName.make(base: base, kind: StagingName.partial)
            // Unsafe: `CString.with`'s pointer to `mkdirat`. Safe: its NUL-terminated copy of `name`, valid inside
            // the body, which the call returns within.
            let made = unsafe CString.with(name.span.bytes) { unsafe Sys.mkdirat(parent, $0, 0o700) }
            if made != 0 {
                if errno == EEXIST { continue }
                let code = errno
                Sys.close(parent)
                throw .system("mkdir", path: parentPath.string, code: code)
            }
            // Unsafe: `CString.with`'s pointer to `openat`. Safe: its NUL-terminated copy of `name`, as above.
            let root = unsafe CString.with(name.span.bytes) { unsafe Sys.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard root >= 0 else {
                let code = errno
                Sys.close(parent)
                throw .system("open", path: parentPath.string, code: code)
            }
            var path = parentPath
            path.append(String(decoding: name, as: UTF8.self))
            return try Destination(root: root, path: path, options: options, staging: (parent, name))
        }
        Sys.close(parent)
        throw .exists(final.string)
    }

    /// Moves a staging destination into place as `final` (in the same parent), atomically and without replacing
    /// anything (`renameatx_np` with `RENAME_EXCL`). With `uniquing`, a taken name becomes `NAME 2`, `NAME 3`, … as the
    /// Finder and Archive Utility name them. A folder locked by its root entry's flags is published with them.
    ///
    /// - Returns: Where it went.
    /// - Throws: ``DiskError/refused(_:)`` if `final`'s parent is another directory than the staging directory's (it
    ///   goes only beside it: ``staging(for:options:)``'s `final`).
    @discardableResult
    public func publish(as final: FilePath, uniquing: Bool = true) throws(DiskError) -> FilePath {
        guard let staging else { throw .refused("publish: not a staging destination") }
        try checkSibling(final)
        let whole = final.lastComponent?.string ?? "Extracted"
        let (base, ext) = Self.uniquingParts(whole)
        /// The folder's locking flags (an archive's entry for its root gave them), lifted for the rename.
        var lifted: UInt32?
        defer { if let lifted { _ = Sys.fchflags(root, lifted) } }
        for attempt in 1...10_000 {
            let name = attempt == 1 ? whole : "\(base) \(attempt)\(ext)"
            // Unsafe (both lines): two C strings to `renameExclusively`. Safe: `from` is `CString.with`'s NUL-terminated
            // copy of the staging name and `$0` is `withCString`'s; each is valid inside its closure; the call is in both.
            var moved = unsafe CString.with(staging.name.span.bytes) { from in
                name.withCString { unsafe Self.renameExclusively(staging.parent, from, staging.parent, $0) }
            }
            if moved != 0, errno == EPERM, lifted == nil, let flags = Self.liftLocks(root) {
                // A locked folder (`uchg`, `uappnd`) isn't renamed: its flags lifted through its descriptor for the
                // rename and put back after (the `defer`), as `setAside` does for an item.
                lifted = flags
                // Unsafe: as above.
                moved = unsafe CString.with(staging.name.span.bytes) { from in
                    name.withCString { unsafe Self.renameExclusively(staging.parent, from, staging.parent, $0) }
                }
            }
            if moved == 0 {
                if let restored = lifted {
                    _ = Sys.fchflags(root, restored)
                    lifted = nil
                }
                close()
                return final.removingLastComponent().appending(name)
            }
            let code = errno
            guard code == EEXIST, uniquing else { throw .system("rename", path: final.string, code: code) }
        }
        throw .exists(final.string)
    }

    /// The locking flags that stop a rename (`EPERM`): `UF_IMMUTABLE`, `UF_APPEND`, and `SF_IMMUTABLE`, `SF_APPEND` (only
    /// root lifts those).
    private static var renameLocks: UInt32 { UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) }

    /// Lifts an open item's locking flags: the flags to put back after, or `nil` if it has none (or they can't be lifted).
    private static func liftLocks(_ descriptor: Int32) -> UInt32? {
        var info = stat()
        guard Sys.fstat(descriptor, &info) == 0, info.st_flags & renameLocks != 0,
              Sys.fchflags(descriptor, info.st_flags & ~renameLocks) == 0
        else { return nil }
        return info.st_flags
    }

    /// Refuses a `final` whose parent is another directory than the staging directory's: publishing renames within that
    /// directory (never into another), so a name in another one would say where it didn't go. Compared by the
    /// directories themselves (device and inode), not their spellings; a parent no longer at its path (renamed since
    /// the staging directory was made) isn't another directory, and publishing goes on in the staging directory's.
    private func checkSibling(_ final: FilePath) throws(DiskError) {
        guard let staging else { return }
        let parentPath = final.components.count == 1 && final.root == nil ? FilePath(".") : final.removingLastComponent()
        var given = stat(), own = stat()
        // Unsafe: `withPlatformString`'s C string to `fstatat`, which fills `given`. Safe: NUL-terminated, valid inside
        // the closure; `given` is a local.
        guard unsafe parentPath.withPlatformString({ unsafe Sys.fstatat(AT_FDCWD, $0, &given, 0) }) == 0, Sys.fstat(staging.parent, &own) == 0
        else { return }
        if given.st_dev != own.st_dev || given.st_ino != own.st_ino {
            throw .refused("publish: \(final.string) isn't beside the staging directory")
        }
    }

    /// Publishes a staging destination as Archive Utility publishes an expansion (measured, 2026-11-21): one top-level
    /// item is moved out under its own name, into the staging directory's parent, and the staging directory removed;
    /// anything else (several items, or none) is published together as the folder `final`
    /// (``publish(as:uniquing:)``). Nothing is ever replaced: a taken name becomes `NAME 2`, `NAME 3`, … (`NAME
    /// 2.ext` for a name with an extension).
    ///
    /// The folder keeps the staging directory's mode (0700, as Archive Utility's folders have) unless an entry set it
    /// (an archive's entry for its root); the quarantine it gets is the options' (``DestinationOptions/quarantinesDestination``).
    /// A single item keeps everything its entries gave it (locking flags included: lifted for the rename and put back).
    /// `final`'s parent must be the staging directory's, as for ``publish(as:uniquing:)``.
    ///
    /// - Parameter topLevel: The archive's top-level names as the extraction planned them
    ///   (``ExtractionReport/topLevelNames``): Archive Utility counts the archive's names, not what's on disk, so several
    ///   names publish the folder even when one item came out (a duplicate dropped, an entry that failed). One name
    ///   still needs one item there (a refused symbolic link or a skipped device publishes the folder). `nil`: the
    ///   listing alone decides.
    /// - Returns: Where the item or folder went.
    @discardableResult
    public func publishUnwrapped(as final: FilePath, topLevel: TopLevelNames? = nil) throws(DiskError) -> FilePath {
        guard let staging else { throw .refused("publish: not a staging destination") }
        if let topLevel, !topLevel.isSingle { return try publish(as: final, uniquing: true) }
        try checkSibling(final)
        guard let name = try onlyItem() else { return try publish(as: final, uniquing: true) }
        let text = String(decoding: name, as: UTF8.self)
        let (base, ext) = Self.uniquingParts(text)
        let parentPath = final.removingLastComponent()
        var lentWrite: mode_t?
        /// The item, open while its locking flags are lifted for the rename (`EPERM`), and the flags to put back.
        var locked: (descriptor: Int32, flags: UInt32)?
        defer {
            if let locked {
                _ = Sys.fchflags(locked.descriptor, locked.flags)
                Sys.close(locked.descriptor)
            }
        }
        /// The spelling the item is renamed through: the listing's, unless the volume finds it only through another.
        var source = name
        var triedSpellings = false
        for attempt in 1...10_000 {
            let candidate = attempt == 1 ? text : "\(base) \(attempt)\(ext)"
            // Unsafe (both lines): two C strings to `renameExclusively`. Safe: `from` is `CString.with`'s NUL-terminated
            // copy of the item's name and `$0` is `withCString`'s; each is valid inside its closure; the call is in both.
            var moved = unsafe CString.with(source.span.bytes) { from in
                candidate.withCString { unsafe Self.renameExclusively(root, from, staging.parent, $0) }
            }
            var code = errno
            if moved != 0, code == ENOENT, !triedSpellings {
                // FAT lists an item made under a composed name decomposed, but renames it only through the spelling
                // that made it (`stat` finds either): the other normalizations, whichever attempt first gets here (a
                // taken name fails before the source is looked up: `EEXIST` first, `ENOENT` at `NAME 2`). The one that
                // works is kept for the attempts after.
                triedSpellings = true
                for spelling in Self.otherSpellings(of: name) {
                    // Unsafe: as above, with the other spelling.
                    moved = unsafe CString.with(spelling.span.bytes) { from in
                        candidate.withCString { unsafe Self.renameExclusively(root, from, staging.parent, $0) }
                    }
                    code = errno
                    if moved == 0 || code != ENOENT {
                        source = spelling
                        break
                    }
                }
            }
            if moved != 0, code == EPERM, locked == nil {
                // A locked item (`uchg`, `uappnd`) isn't renamed: its flags lifted through a descriptor for the rename
                // and put back after (the `defer`), as `setAside` does.
                // Unsafe: the item's name to `openat` (the item itself, a link not followed). Safe: `CString.with`'s
                // NUL-terminated copy, valid inside the body.
                let item = unsafe CString.with(source.span.bytes) { unsafe Sys.openat(root, $0, O_RDONLY | O_SYMLINK | O_CLOEXEC) }
                if item >= 0, let flags = Self.liftLocks(item) {
                    locked = (item, flags)
                    // Unsafe: as for the first rename.
                    moved = unsafe CString.with(source.span.bytes) { from in
                        candidate.withCString { unsafe Self.renameExclusively(root, from, staging.parent, $0) }
                    }
                    code = errno
                } else if item >= 0 {
                    Sys.close(item)
                }
            }
            if moved != 0, code == EACCES, lentWrite == nil {
                // A directory moved to another parent needs write permission on itself (its `..` changes): lend a
                // read-only one the owner's write bit for the rename.
                var info = stat()
                // Unsafe (the next two): the item's name to `fstatat` (which fills `info`) and to `fchmodat`. Safe:
                // `CString.with`'s NUL-terminated copy, valid inside each body; `info` is a local `stat`.
                let found = unsafe CString.with(source.span.bytes) { unsafe Sys.fstatat(root, $0, &info, AT_SYMLINK_NOFOLLOW) }
                guard found == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & S_IWUSR == 0,
                      unsafe CString.with(source.span.bytes, { unsafe Sys.fchmodat(root, $0, (info.st_mode & 0o7777) | S_IWUSR, AT_SYMLINK_NOFOLLOW) }) == 0
                else { throw .system("rename", path: path.appending(text).string, code: EACCES) }
                lentWrite = info.st_mode & 0o7777
                // Unsafe: as for the first rename.
                moved = unsafe CString.with(source.span.bytes) { from in
                    candidate.withCString { unsafe Self.renameExclusively(root, from, staging.parent, $0) }
                }
                code = errno
            }
            if moved == 0 {
                // Unsafe: the new name to `fchmodat`. Safe: `withCString`'s, valid inside the closure.
                if let lentWrite { _ = candidate.withCString { unsafe Sys.fchmodat(staging.parent, $0, lentWrite, AT_SYMLINK_NOFOLLOW) } }
                discardEmptied()
                return parentPath.appending(candidate)
            }
            guard code == EEXIST else {
                // Unsafe: the item's name to `fchmodat`. Safe: `CString.with`'s NUL-terminated copy, valid in the body.
                if let lentWrite { _ = unsafe CString.with(source.span.bytes) { unsafe Sys.fchmodat(root, $0, lentWrite, AT_SYMLINK_NOFOLLOW) } }
                throw .system("rename", path: path.appending(text).string, code: code)
            }
        }
        throw .exists(parentPath.appending(text).string)
    }

    /// `unlinkat` of `name` (a name, or a path from `directory`) for `.replace`; where the volume finds the item through
    /// `name` but unlinks it only through the spelling that made it (exFAT: `ENOENT` through the decomposed spelling of
    /// a name made composed, which is also how it lists it; probed), through another normalization of the name or of
    /// the listed one, checked to be the same item (device and inode, and only one name: no hard-link sibling).
    ///
    /// - Returns: 0, or -1 with `errno` set.
    func unlinkItem(_ directory: Int32, _ name: UnsafePointer<CChar>, flags: Int32) -> Int32 {
        // The caller's contract: `name` NUL-terminated, valid for the call.
        // Unsafe: `name` to `unlinkat`. Safe: as above; read only during the call.
        if unsafe Sys.unlinkat(directory, name, flags) == 0 { return 0 }
        guard errno == ENOENT else { return -1 }
        var item = stat()
        // Unsafe: `name` to `fstatat`, which fills `item`. Safe: as above; `item` is a local.
        guard unsafe Sys.fstatat(directory, name, &item, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0, item.st_nlink == 1 else {
            errno = ENOENT
            return -1
        }
        // Unsafe: `name`'s length, and its bytes read by `lastSlash`. Safe: NUL-terminated.
        let count = unsafe strlen(name)
        var slash = count - 1
        // Unsafe: reads byte `slash`. Safe: `0 <= slash < count`.
        while slash >= 0, unsafe name[slash] != 0x2F {
            slash -= 1
        }
        // Unsafe: the parent's path (a NUL-terminated copy of `name`'s first `slash` bytes) or a literal to `openat`.
        // Safe: each valid for its call.
        let parent = slash > 0
            ? unsafe CString.with(UnsafeRawPointer(name), count: slash) { unsafe Sys.openat(directory, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath) }
            : unsafe Sys.openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else {
            errno = ENOENT
            return -1
        }
        defer { Sys.close(parent) }
        // The candidates: the leaf's other normalizations (exFAT unlinks an item made composed only through the
        // composed spelling, and lists it decomposed), then the names the directory lists for the same item, and theirs.
        // Unsafe: the leaf's bytes, after the slash. Safe: within `name`, before its NUL.
        let leaf = unsafe [UInt8](UnsafeRawBufferPointer(start: name + (slash + 1), count: count - slash - 1))
        var candidates = Self.otherSpellings(of: leaf)
        for listed in Self.listedNames(of: item, in: parent) {
            candidates.append(listed)
            candidates.append(contentsOf: Self.otherSpellings(of: listed))
        }
        for candidate in candidates where candidate != leaf {
            var info = stat()
            // Unsafe (the next two): the candidate's NUL-terminated copy to `fstatat` and `unlinkat`. Safe: valid inside
            // each body; `info` is a local.
            guard unsafe CString.with(candidate.span.bytes, { unsafe Sys.fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
                  info.st_dev == item.st_dev, info.st_ino == item.st_ino
            else { continue }
            if unsafe CString.with(candidate.span.bytes, { unsafe Sys.unlinkat(parent, $0, flags & AT_REMOVEDIR) }) == 0 { return 0 }
        }
        errno = ENOENT
        return -1
    }

    /// The names `directory` lists for `item` (its device and inode).
    private static func listedNames(of item: stat, in directory: Int32) -> [[UInt8]] {
        // `fdopendir` takes the descriptor it's given: a duplicate, so the caller's stays open.
        let own = Sys.duplicate(directory)
        guard own >= 0 else { return [] }
        // Unsafe: `fdopendir` returns a stream pointer, which takes `own`. Safe: checked for `nil`; closed once (the
        // `defer`) on every path after.
        guard let stream = unsafe fdopendir(own) else {
            Sys.close(own)
            return []
        }
        // Unsafe: `closedir` on the stream. Safe: open until then, closed exactly once.
        defer { unsafe Sys.closedir(stream, descriptor: own) }
        var names: [[UInt8]] = []
        // Unsafe: `readdir` on the stream. Safe: the entry is valid for this iteration only, where it's used.
        while let entry = unsafe readdir(stream) {
            // Unsafe: the entry's name, as a C string, to `fstatat` and copied out. Safe: `d_name` is NUL-terminated
            // within the entry, valid inside this iteration's closure.
            let name: [UInt8]? = unsafe withUnsafePointer(to: entry.pointee.d_name) { tuple in
                let listed = unsafe UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                if unsafe strcmp(listed, ".") == 0 || strcmp(listed, "..") == 0 { return nil }
                var info = stat()
                guard unsafe Sys.fstatat(directory, listed, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == item.st_dev, info.st_ino == item.st_ino
                else { return nil }
                return unsafe [UInt8](UnsafeRawBufferPointer(start: listed, count: strlen(listed)))
            }
            if let name { names.append(name) }
        }
        return names
    }

    /// How a taken name is uniqued (`NAME 2`, `NAME 2.ext`): its base and its extension (with the dot). A name whose base
    /// would be empty, `.`, or `..` (`..gz`, `...gz`, `.zip`) is uniqued whole, as Archive Utility does (`..gz 2`).
    static func uniquingParts(_ name: String) -> (base: String, ext: String) {
        guard let component = FilePath.Component(name), let ext = component.extension else { return (name, "") }
        let stem = component.stem
        if stem.isEmpty || stem == "." || stem == ".." { return (name, "") }
        return (stem, ".\(ext)")
    }

    /// `name` composed (NFC) and decomposed (NFD), each where it differs from `name`: the spellings a volume may know an
    /// item by when its listing gives another. Empty for an ASCII name; a name that isn't UTF-8 has none.
    static func otherSpellings(of name: [UInt8]) -> [[UInt8]] {
        guard name.contains(where: { $0 >= 0x80 }) else { return [] }
        #if !canImport(Darwin)
        // Linux: Foundation's normalization (Core Foundation isn't public there).
        guard let string = String(validating: name, as: UTF8.self) else { return [] }
        var spellings: [[UInt8]] = []
        for form in [string.precomposedStringWithCanonicalMapping, string.decomposedStringWithCanonicalMapping] {
            let bytes = Array(form.utf8)
            if bytes != name, !spellings.contains(bytes) { spellings.append(bytes) }
        }
        return spellings
        #else
        let utf8 = CFStringBuiltInEncodings.UTF8.rawValue
        // Unsafe: the name's bytes to `CFStringCreateWithBytes`, which copies them. Safe: the buffer is valid inside the
        // closure, `count` bytes long.
        guard let string = name.withUnsafeBufferPointer({ unsafe CFStringCreateWithBytes(nil, $0.baseAddress, $0.count, utf8, false) })
        else { return [] }
        var spellings: [[UInt8]] = []
        for form in [CFStringNormalizationForm.C, .D] {
            guard let mutable = CFStringCreateMutableCopy(nil, 0, string) else { continue }
            CFStringNormalize(mutable, form)
            let range = CFRange(location: 0, length: CFStringGetLength(mutable))
            var used = 0
            // Unsafe: `CFStringGetBytes` measuring (no buffer) into a local. Safe: `nil` and 0 for the buffer.
            _ = unsafe CFStringGetBytes(mutable, range, utf8, 0, false, nil, 0, &used)
            var bytes = [UInt8](repeating: 0, count: used)
            // Unsafe: `CFStringGetBytes` into `bytes`. Safe: `used` bytes, as measured above, fit the buffer exactly.
            _ = bytes.withUnsafeMutableBufferPointer { unsafe CFStringGetBytes(mutable, range, utf8, 0, false, $0.baseAddress, used, nil) }
            if bytes != name, !spellings.contains(bytes) { spellings.append(bytes) }
        }
        return spellings
        #endif
    }

    /// Renames `from` (in `fromDirectory`) to `to` (in `toDirectory`) without replacing anything: `renameatx_np` with
    /// `RENAME_EXCL`. A volume without it (exFAT, FAT: `ENOTSUP`) gets a placeholder made exclusively under the new
    /// name (a directory for a directory, an empty file otherwise), which the rename then replaces: only the
    /// placeholder can be replaced, never an item someone else made there.
    ///
    /// - Returns: 0, or -1 with `errno` set (`EEXIST`: the name is taken).
    static func renameExclusively(_ fromDirectory: Int32, _ from: UnsafePointer<CChar>, _ toDirectory: Int32, _ to: UnsafePointer<CChar>) -> Int32 {
        // The caller's contract: both names NUL-terminated, valid for the call.
        // Unsafe: both names to `renameatx`. Safe: as above; read only during the call.
        if unsafe Sys.renameatx(fromDirectory, from, toDirectory, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let code = errno
        guard isUnsupported(code) else { return -1 }
        var info = stat()
        // Unsafe: `from` to `fstatat`, which fills `info`. Safe: NUL-terminated; `info` is a local.
        guard unsafe Sys.fstatat(fromDirectory, from, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return -1 }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        if isDirectory {
            // Unsafe: `to` to `mkdirat`. Safe: NUL-terminated; read only during the call.
            guard unsafe Sys.mkdirat(toDirectory, to, 0o700) == 0 else { return -1 }
        } else {
            // Unsafe: `to` to `openat`. Safe: NUL-terminated; read only during the call.
            let placeholder = unsafe Sys.openat(toDirectory, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard placeholder >= 0 else { return -1 }
            Sys.close(placeholder)
        }
        // Unsafe: both names to `renameatx` (no flags: `renameat`). Safe: as above.
        if unsafe Sys.renameatx(fromDirectory, from, toDirectory, to, 0) == 0 { return 0 }
        let failure = errno
        // Unsafe: `to` to `unlinkat`. Safe: NUL-terminated; read only during the call.
        _ = unsafe Sys.unlinkat(toDirectory, to, isDirectory ? AT_REMOVEDIR : 0)
        errno = failure
        return -1
    }

    /// The name of the destination's only item, or `nil` if it holds none or several. On a volume without native
    /// extended attributes, `._NAME` beside `NAME` is `NAME`'s attributes (AppleDouble: every item has one there, the
    /// kernel's provenance attribute alone makes it), not an item: a rename of `NAME` takes it along.
    func onlyItem() throws(DiskError) -> [UInt8]? {
        // `fdopendir` takes the descriptor it's given (and `closedir` closes it): a second one, so `root` stays open.
        // Unsafe: a literal's C string to `openat`. Safe: NUL-terminated, read only during the call.
        let directory = unsafe Sys.openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw .system("open", path: path.string, code: errno) }
        // Unsafe: `fdopendir` returns a stream pointer. Safe: checked for `nil`; used only in this function, which
        // closes it once (the `defer`) on every path after this guard.
        guard let stream = unsafe fdopendir(directory) else {
            let code = errno
            Sys.close(directory)
            throw .system("opendir", path: path.string, code: code)
        }
        // Unsafe: `closedir` on the stream. Safe: open until then, closed exactly once, and not used after.
        defer { unsafe Sys.closedir(stream, descriptor: directory) }
        var only: [UInt8]?
        /// A `._` name, on a volume without native extended attributes: an item's AppleDouble file, or an item.
        var appleDouble: [UInt8]?
        // Unsafe: `readdir` on the stream, returning a pointer to an entry. Safe: the open stream; the entry is the
        // stream's, valid until the next `readdir` or `closedir` on it, and used only in this iteration's body.
        while let entry = unsafe readdir(stream) {
            // Unsafe: a pointer to the entry's `d_name`, through `entry.pointee`. Safe: the entry is valid for this
            // iteration, and the pointer is used only inside the closure, which copies the name's bytes (to its NUL,
            // within the record) into an array.
            let name: [UInt8] = unsafe withUnsafePointer(to: entry.pointee.d_name) { tuple in
                // Unsafe: rebinds the tuple of `CChar`s to bytes and measures the name. Safe: a homogeneous tuple of
                // `CChar` is laid out as an array of them; `d_name` is NUL-terminated within it.
                let bytes = unsafe UnsafeRawPointer(tuple)
                return unsafe Array(UnsafeRawBufferPointer(start: bytes, count: strlen(bytes.assumingMemoryBound(to: CChar.self))))
            }
            if name == [0x2E] || name == [0x2E, 0x2E] { continue }
            if !hasNativeExtendedAttributes, name.starts(with: [0x2E, 0x5F]) {
                // Two `._` names: two items at least.
                if appleDouble != nil { return nil }
                appleDouble = name
                continue
            }
            if only != nil { return nil }
            only = name
        }
        guard let appleDouble else { return only }
        guard let only else { return appleDouble }
        // `._NAME` with `NAME` is one item; with another name, two.
        return appleDouble.count == only.count + 2 && appleDouble.dropFirst(2).elementsEqual(only) ? only : nil
    }

    /// Discards a staging destination and everything in it (after a failure or cancellation), and closes it
    /// (``close()``). Instant whatever it holds: the directory is renamed aside (`.NAME.discarded-…`, hidden, in the same
    /// parent) and removed on a background queue (a ``Removal``), so nothing the user sees remains when this returns.
    /// A process that ends before the removal does leaves the directory for ``sweepAbandoned(in:)``. A destination
    /// that isn't a staging one is only closed: what it wrote stays.
    ///
    /// - Returns: The removal, for a caller that waits for it (a test); `nil` for a destination that isn't a staging
    ///   one.
    @discardableResult
    public func discard() -> Removal? {
        guard let staging else {
            close()
            return nil
        }
        // The removal's own descriptor of the directory: it empties that directory, whatever is renamed afterwards,
        // and removes the name only while it's still this directory.
        let held = Sys.duplicate(root)
        rootSlot.close()
        // Renamed aside, so the staging name is free and the tree out of the way at once; if that fails (it shouldn't:
        // the parent and the name are this destination's), the removal takes the staging name itself.
        var name = staging.name
        for _ in 0..<64 {
            let aside = StagingName.make(base: Self.baseName(ofStaging: staging.name), kind: StagingName.discarded)
            // Unsafe (both lines): two C strings to `renameExclusively`. Safe: `CString.with`'s NUL-terminated copies,
            // each valid inside its closure; the call is in both.
            let moved = unsafe CString.with(staging.name.span.bytes) { from in
                unsafe CString.with(aside.span.bytes) { unsafe Self.renameExclusively(staging.parent, from, staging.parent, $0) }
            }
            if moved == 0 {
                name = aside
                break
            }
            if errno != EEXIST { break }
        }
        // The removal's own descriptor of the parent: this destination's closes now.
        let parent = Sys.duplicate(staging.parent)
        if parent < 0 || held < 0 {
            // Out of descriptors: removed here, as before.
            if held >= 0 { Sys.close(held) }
            if parent >= 0 { Sys.close(parent) }
            TreeRemoval.remove(name: name, in: staging.parent)
            close()
            return nil
        }
        close()
        return Removal(directory: held, name: name, in: parent)
    }

    /// Removes a staging directory its only item was moved out of: empty (one `rmdir`, done before this returns), or
    /// holding what a volume adds (an AppleDouble `._` file left by a failed move), discarded as any staging directory.
    func discardEmptied() {
        guard let staging else { return close() }
        rootSlot.close()
        // Unsafe: `CString.with`'s NUL-terminated copy of the name to `unlinkat`. Safe: valid inside the closure.
        let removed = unsafe CString.with(staging.name.span.bytes) { unsafe Sys.unlinkat(staging.parent, $0, AT_REMOVEDIR) } == 0
        if removed {
            close()
        } else {
            discard()
        }
    }

    /// The `NAME` part of a staging directory's name (`.NAME.partial-…`), for its discarded name.
    static func baseName(ofStaging name: [UInt8]) -> String {
        let marker = Array(".\(StagingName.partial)-".utf8)
        var end = max(0, name.count - marker.count)
        while end > 0, !name[end..<(end + marker.count)].elementsEqual(marker) {
            end -= 1
        }
        return end > 1 ? String(decoding: name[1..<end], as: UTF8.self) : "Extracted"
    }

    // MARK: Modes

    /// The mode an entry ends with: the archived mode (or the kind's default), special bits stripped unless kept, the
    /// umask applied unless exact.
    @inline(__always)
    func finalMode(_ mode: UInt16?, default fallback: mode_t) -> mode_t {
        var result = mode.map { mode_t($0) & 0o7777 } ?? fallback
        if !options.keepsSpecialBits { result &= 0o777 }
        if options.permissions == .umask { result &= ~umask }
        return result
    }

    /// The mode a file is created with: owner-writable (and readable) whatever its final mode.
    @inline(__always)
    func creationMode(_ final: mode_t) -> mode_t { (final & 0o777) | 0o600 }

    /// What `open`/`mkdir` leaves for `requested` (the kernel applies the umask).
    @inline(__always)
    func createdMode(_ requested: mode_t) -> mode_t { requested & ~umask & 0o777 }

    /// The flags to set: `UF_COMPRESSED` from the writer, the archived flags if restored (`SF_` only as root).
    @inline(__always)
    func finalFlags(_ flags: UInt32, compressed: Bool) -> UInt32 {
        var result: UInt32 = 0
        if options.restoresFlags {
            result = flags & ~UInt32(UF_COMPRESSED)
            if !isRoot { result &= 0x0000_FFFF }
        }
        if compressed { result |= UInt32(UF_COMPRESSED) }
        return result
    }

    @inline(__always)
    func finalOwner(_ owner: Owner?) -> Owner? {
        options.restoresOwnership && isRoot ? owner : nil
    }

    /// The one `fsetattrlist` that finishes an entry, or an empty list if there's nothing to change.
    ///
    /// - Parameter created: The mode the entry has now.
    func attributes(_ metadata: EntryMetadata, mode final: mode_t, created: mode_t, compressed: Bool) -> AttributeList {
        let flags = finalFlags(metadata.flags, compressed: compressed)
        return AttributeList(
            times: metadata.times, owner: finalOwner(metadata.owner), mode: final != created ? final : nil,
            flags: flags != 0 ? flags : nil
        )
    }

    // MARK: Primitives

    /// Creates a file for writing: `name` in `directory` (a path from the destination, or a name in an open parent),
    /// never through a symbolic link.
    ///
    /// - Returns: The descriptor, or -1 if it exists and the policy is ``ExistingItemPolicy/skip``.
    func createFile(_ directory: Int32, _ name: UnsafePointer<CChar>, mode: mode_t, path: PathRef) throws(DiskError) -> Int32 {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY | openBeneath
        // Unsafe: `name` to `openat`. Safe: the caller's NUL-terminated name, valid and unchanged for this call (the
        // parameter's contract); read only during the call.
        var descriptor = unsafe Sys.openat(directory, name, flags, mode)
        if descriptor >= 0 { return descriptor }
        // Unsafe: `name` to `code`. Safe: as above.
        var code = unsafe VolumeSpace.code(errno, directory: directory, name: name)
        if code == EEXIST {
            switch options.existingItems {
            case .fail: throw .exists(path.string)
            case .skip: return -1
            case .replace:
                // A file or link (not a directory: `unlinkat` without `AT_REMOVEDIR` leaves those), the name itself.
                // Unsafe (the next two): `name` to `unlinkat` and to `openat` again. Safe: the caller's NUL-terminated
                // name, as above; read only during each call.
                if unsafe unlinkItem(directory, name, flags: AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0 {
                    descriptor = unsafe Sys.openat(directory, name, flags, mode)
                    if descriptor >= 0 { return descriptor }
                }
                code = errno
                if code == EPERM || code == EISDIR { throw .exists(path.string) }
            }
        }
        throw .system("open", path: path, code: code)
    }

    /// Sets the quarantine and the attributes on an open entry: the last calls before `close`.
    @inline(__always)
    func finish(_ descriptor: Int32, attributes: inout AttributeList, path: PathRef) throws(DiskError) {
        try quarantine(descriptor, path: path)
        try apply(&attributes, descriptor, path: path)
    }

    /// Sets `attributes` on an open item. Flags the volume refuses (`EINVAL`, `ENOTSUP`: exFAT and FAT keep only
    /// `UF_HIDDEN` and `UF_IMMUTABLE`) are dropped on a retry and the item counted in
    /// ``VolumeShortfalls/itemsWithoutFlags``; any other failure throws.
    @inline(__always)
    func apply(_ attributes: inout AttributeList, _ descriptor: Int32, path: PathRef) throws(DiskError) {
        if attributes.apply(descriptor) == 0 { return }
        try applyWithoutRefusedFlags(&attributes, descriptor, code: errno, path: path)
    }

    /// The retry: the flags every volume with flags keeps (and `UF_COMPRESSED`, which the writer set because the
    /// volume compresses), then only `UF_COMPRESSED`. Out of line: only a failure gets here.
    @inline(never)
    func applyWithoutRefusedFlags(_ attributes: inout AttributeList, _ descriptor: Int32, code: Int32, path: PathRef) throws(DiskError) {
        try applyWithoutRefusedFlags(&attributes, code: code, path: path) { $0.apply(descriptor) }
    }

    /// Sets `attributes` on the item at `name` (a path from the destination, NUL-terminated) by name: `setattrlistat`
    /// from the destination's descriptor, following no link in any component (`FSOPT_NOFOLLOW_ANY`) and, as `openat`
    /// does here, staying beneath it (``DestinationOptions/resolvesBeneath``). One call where opening the item, setting
    /// them, and closing it take three. The flags retry as ``apply(_:_:path:)``'s.
    func apply(_ attributes: inout AttributeList, named name: UnsafePointer<CChar>, path: PathRef) throws(DiskError) {
        let options = openBeneath != 0 ? UInt32(FSOPT_RESOLVE_BENEATH) : 0
        // Unsafe: `name` to `setattrlistat`. Safe: the caller's NUL-terminated path, valid for the call.
        if unsafe attributes.apply(root, name, options: options) == 0 { return }
        let code = errno
        // Unsafe: `name` again, inside the retry. Safe: as above (the retry runs within this call).
        try applyWithoutRefusedFlags(&attributes, code: code, path: path) { unsafe $0.apply(root, name, options: options) }
    }

    /// The retry of ``applyWithoutRefusedFlags(_:_:code:path:)``, setting through `set` (by descriptor or by name).
    @inline(never)
    private func applyWithoutRefusedFlags(
        _ attributes: inout AttributeList, code: Int32, path: PathRef, _ set: (inout AttributeList) -> Int32
    ) throws(DiskError) {
        let compressed = UInt32(UF_COMPRESSED)
        guard code == EINVAL || code == ENOTSUP || code == EOPNOTSUPP, let flags = attributes.flags, flags & ~compressed != 0 else {
            throw .system("setattrlist", path: path, code: code)
        }
        let kept = flags & (compressed | UInt32(UF_HIDDEN) | UInt32(UF_IMMUTABLE))
        // Each retry once: the second is skipped when it's the first again (no flags kept, or only `UF_COMPRESSED`),
        // which would replace flags the first already dropped (a trap).
        var tried = flags
        for retry in [kept, flags & compressed] where retry != tried {
            tried = retry
            attributes.replaceFlags(with: retry != 0 ? retry : nil)
            if set(&attributes) == 0 {
                countShortfall(.withoutFlags)
                return
            }
        }
        throw .system("setattrlist", path: path, code: code)
    }

    /// Opens `path`'s parent without following links (or uses the destination for a single name) and calls `body`
    /// with it and the last component, for the calls that take no flags: `mkdirat`, `symlinkat`, `mkfifoat`, `mknodat`.
    ///
    /// - Parameter path: NUL-terminated, valid.
    func withParent<R>(of path: UnsafePointer<CChar>, count: Int, _ body: (Int32, UnsafePointer<CChar>) throws(DiskError) -> R) throws(DiskError) -> R {
        // The caller's contract: `path` has `count` bytes and then a NUL, valid and unchanged for this call.
        var slash = count - 1
        // Unsafe: reads byte `slash` of `path`. Safe: `0 <= slash < count` (tested first), within the path's bytes.
        while slash >= 0, unsafe path.advanced(by: slash).pointee != 0x2F {
            slash -= 1
        }
        // Unsafe: `path` to `body`, as the name. Safe: the caller's NUL-terminated path, valid for this call, which
        // `body` (non-escaping) returns within.
        guard slash > 0 else { return try unsafe body(root, path) }
        // Unsafe (the next two lines): the path's first `slash` bytes to `CString.with`, and its NUL-terminated copy
        // to `openat`. Safe: `slash < count`, within the path; the copy is valid inside the body, where the call is.
        let parent = unsafe CString.with(UnsafeRawPointer(path), count: slash) {
            unsafe Sys.openat(root, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath)
        }
        // Unsafe: a `PathRef` over the path's first `slash` bytes. Safe: within the caller's path; read at once, into
        // the error's string.
        guard parent >= 0 else { throw unsafe .system("open", path: PathRef(UnsafeRawPointer(path), count: slash), code: errno) }
        defer { Sys.close(parent) }
        // Unsafe: a pointer past the slash to `body`, as the name. Safe: `slash + 1 <= count`, so it points into the
        // path or at its NUL: a NUL-terminated string, valid for this call, which `body` returns within.
        return try unsafe body(parent, path + slash + 1)
    }

    /// How ``makeDirectory(_:_:mode:path:)`` found a directory.
    enum DirectoryOutcome: Equatable {
        /// It made it.
        case made
        /// It was there, owner-writable already.
        case existed
        /// It was there with this mode, which lacked the owner's read, write, or search: lent them (0700) while its
        /// contents go in, to be put back after (the scheduler's directory pass does).
        case lent(mode_t)
    }

    /// Makes the directory `name` in `directory` (a checked parent), owner-writable while its contents go in; reuses
    /// one that's there.
    func makeDirectory(_ directory: Int32, _ name: UnsafePointer<CChar>, mode: mode_t, path: PathRef) throws(DiskError) -> DirectoryOutcome {
        // The caller's contract: `name` is a NUL-terminated name, valid and unchanged for this call.
        // Unsafe: `name` to `mkdirat`. Safe: as above; read only during the call.
        if unsafe Sys.mkdirat(directory, name, mode | 0o700) == 0 { return .made }
        // Unsafe: `name` to `code`. Safe: as above.
        let code = unsafe VolumeSpace.code(errno, directory: directory, name: name)
        guard code == EEXIST else { throw .system("mkdir", path: path, code: code) }
        var info = stat()
        // Unsafe: `name` to `fstatat`, which fills `info`. Safe: `name` as above; `info` is a local `stat`.
        guard unsafe Sys.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0 else {
            throw .system("stat", path: path, code: errno)
        }
        if info.st_mode & S_IFMT == S_IFDIR {
            guard info.st_mode & 0o700 != 0o700 else { return .existed }
            // Unsafe: `name` to `fchmodat`. Safe: the caller's NUL-terminated name; read only during the call.
            let lent = unsafe Sys.fchmodat(directory, name, (info.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0
            Sys.countOther()
            return lent ? .lent(info.st_mode & 0o7777) : .existed
        }
        // A file or link where a directory goes.
        // Unsafe (the next two lines): `name` to `unlinkat` and `mkdirat`. Safe: the caller's NUL-terminated name;
        // read only during each call.
        guard options.existingItems == .replace, unsafe unlinkItem(directory, name, flags: AT_SYMLINK_NOFOLLOW_ANY | atBeneath) == 0,
              unsafe Sys.mkdirat(directory, name, mode | 0o700) == 0
        else { throw .notADirectory(path.string) }
        return .made
    }

    /// Makes every missing directory of `path`'s parent, from the top, checking each that was there (a directory, not a
    /// link): the slow path, after a create found no parent.
    func makeParents(of path: UnsafePointer<CChar>, count: Int) throws(DiskError) {
        // The caller's contract: `path` has `count` bytes and then a NUL, valid and unchanged for this call.
        var index = 0
        while index < count {
            // Unsafe: reads byte `index` of `path`. Safe: `index < count` (the loop's condition).
            if unsafe path.advanced(by: index).pointee == 0x2F {
                // Unsafe (the next two lines): the path's first `index` bytes to `CString.with`; its NUL-terminated
                // copy (`prefix`) to `makeDirectory`, with a `PathRef` over the same bytes of `path`. Safe: `index <
                // count`, within the path; the copy is valid inside the body, and the reference is read only
                // during `makeDirectory`, while the caller keeps `path`.
                try unsafe CString.with(UnsafeRawPointer(path), count: index) { prefix throws(DiskError) in
                    _ = try unsafe makeDirectory(root, prefix, mode: 0o755, path: PathRef(UnsafeRawPointer(path), count: index))
                }
            }
            index += 1
        }
    }

    // MARK: Synchronous entries

    /// Makes a directory (and missing parents), and applies its metadata. A directory with read-only permissions is
    /// made owner-writable: call ``finishDirectory(_:metadata:)`` after its contents (the scheduler does).
    package func makeDirectory(_ path: EntryPath, metadata: EntryMetadata = .init()) throws(DiskError) {
        guard !path.isRoot else { return }
        // Unsafe: `CString.with` hands the body a pointer. Safe: its NUL-terminated copy of the path's bytes (an
        // `EntryPath` has no NUL, so `byteCount` bytes before it), valid inside the body, which keeps nothing.
        try unsafe CString.with(path.bytes) { name throws(DiskError) in
            let count = path.bytes.byteCount
            // Unsafe: `name` to `makeParents`. Safe: `count` bytes and a NUL (above), valid for the call.
            try unsafe makeParents(of: name, count: count)
            // Unsafe: `name` to `makeDirectory`, and as a `PathRef`. Safe: NUL-terminated, valid for the call, the
            // only time the reference is read.
            _ = try unsafe makeDirectory(root, name, mode: finalMode(metadata.mode, default: 0o755) & 0o777, path: PathRef(cString: name))
        }
    }

    /// Applies a directory's metadata (after its contents): quarantine, mode, times, flags.
    package func finishDirectory(_ path: EntryPath, metadata: EntryMetadata) throws(DiskError) {
        // Unsafe: `CString.with` hands the body a pointer. Safe: its NUL-terminated copy of the path's bytes (just a NUL
        // for the destination itself), valid inside the body, which keeps nothing.
        try unsafe CString.with(path.bytes) { name throws(DiskError) in
            // Unsafe (the next two lines): a C string to `openat`. Safe: a literal's, or `name` (NUL-terminated,
            // valid in this body); read only during the call.
            let descriptor = path.isRoot
                ? unsafe Sys.openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                : unsafe Sys.openat(root, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath)
            // Unsafe: `name` as a `PathRef`. Safe: NUL-terminated, valid in this body; read at once, into the error.
            guard descriptor >= 0 else { throw unsafe .system("open", path: PathRef(cString: name), code: errno) }
            defer { Sys.close(descriptor) }
            var attributes = AttributeList(
                times: metadata.times, owner: finalOwner(metadata.owner), mode: finalMode(metadata.mode, default: 0o755),
                flags: options.restoresFlags ? finalFlags(metadata.flags, compressed: false) : nil
            )
            if !path.isRoot || options.quarantinesDestination {
                // Unsafe: `name` as a `PathRef`. Safe: as above; read only during the call, inside this body.
                try unsafe quarantine(descriptor, path: PathRef(cString: name))
            }
            // Unsafe: `name` as a `PathRef`. Safe: as above; read only during the call, inside this body.
            try unsafe apply(&attributes, descriptor, path: PathRef(cString: name))
        }
    }

    /// Makes a symbolic link, with its mode and times (on the link itself). With ``SymbolicLinkPolicy/withinDestination``
    /// its target is followed through the links already in the destination (``LinkResolution``); links made after it
    /// aren't checked against it (an extraction's are: it checks every link against the whole plan).
    package func makeSymbolicLink(_ path: EntryPath, to target: RawSpan, metadata: EntryMetadata = .init()) throws(DiskError) {
        guard !path.isRoot else { throw .unsafePath("") }
        if options.symbolicLinks == .withinDestination {
            var resolution = LinkResolution(link: Array(copying: path.bytes), target: Array(copying: target))
            resolving: while true {
                switch resolution.next() {
                case .inside: break resolving
                case .outside: throw .refused("a symbolic link out of the destination: \(String(decoding: Array(copying: path.bytes), as: UTF8.self))")
                case .lookUp: if let next = existingLinkTarget(resolution.resolved) { resolution.follow(next) }
                }
            }
        }
        // Unsafe (the next two lines): `CString.with` hands each body a pointer. Safe: NUL-terminated copies of the
        // path's bytes (`byteCount` of them before the NUL: an `EntryPath` has none) and of the target's, each valid
        // inside its body; nothing below keeps either.
        try unsafe CString.with(path.bytes) { name throws(DiskError) in
            try unsafe CString.with(target) { target throws(DiskError) in
                // Unsafe: `name` to `makeParents`. Safe: `byteCount` bytes and a NUL (above), valid for the call.
                try unsafe makeParents(of: name, count: path.bytes.byteCount)
                // Unsafe: `name` and `target` to `makeSymbolicLink`. Safe: both NUL-terminated and valid for the call,
                // inside both bodies.
                try unsafe makeSymbolicLink(name, count: path.bytes.byteCount, target: target, metadata: metadata, attributes: nil)
            }
        }
    }

    /// Whether a link at `path` (NUL-terminated, `count` bytes) pointing at `target` stays inside the destination.
    static func targetStaysInside(_ path: UnsafePointer<CChar>, count: Int, target: UnsafePointer<CChar>) -> Bool {
        // The caller's contract: `path` has `count` bytes and then a NUL; `target` is NUL-terminated; both valid for
        // the call.
        // Unsafe: `strlen` reads `target` to its NUL. Safe: NUL-terminated (above).
        let targetCount = unsafe strlen(target)
        // Unsafe: reads `target`'s first byte. Safe: `targetCount > 0` here (tested first): a byte of the string.
        if targetCount == 0 || (unsafe target.pointee) == 0x2F { return false }
        // Depth of the link's directory, then walk the target's components.
        var depth = 0
        // Unsafe: reads byte `index` of `path`. Safe: `index < count`, within the path's bytes.
        for index in 0..<count where unsafe path.advanced(by: index).pointee == 0x2F {
            depth += 1
        }
        var start = 0
        for index in 0...targetCount {
            // Unsafe: reads byte `index` of `target`. Safe: only when `index < targetCount` (the condition before it).
            let byte = index < targetCount ? unsafe target.advanced(by: index).pointee : 0x2F
            guard byte == 0x2F else { continue }
            let length = index - start
            // Unsafe (this line and the `else if`): reads the component's first byte, and its second when it has two.
            // Safe: `length > 0` where the first is read and `length == 2` where the second is, and the component
            // ends at `index <= targetCount`, so `start` (and `start + 1`) are under `targetCount`.
            if length == 2, unsafe target.advanced(by: start).pointee == 0x2E, unsafe target.advanced(by: start + 1).pointee == 0x2E {
                depth -= 1
                if depth < 0 { return false }
            } else if length > 0, !(length == 1 && (unsafe target.advanced(by: start).pointee) == 0x2E) {
                depth += 1
            }
            start = index + 1
        }
        return true
    }

    /// The target of the symbolic link already at `path` (from the destination, no link before its last component), or
    /// `nil` if what's there isn't one (or nothing is).
    func existingLinkTarget(_ path: [UInt8]) -> [UInt8]? {
        var info = stat()
        // Unsafe: `CString.with`'s NUL-terminated copy of the path to `fstatat`, which fills `info`. Safe: valid inside
        // the body; `info` is a local.
        let found = unsafe CString.with(path.span.bytes) { unsafe Sys.fstatat(root, $0, &info, AT_SYMLINK_NOFOLLOW_ANY | atBeneath) }
        guard found == 0, info.st_mode & S_IFMT == S_IFLNK else { return nil }
        var target = [UInt8](repeating: 0, count: Int(PATH_MAX))
        Sys.countOther()
        // Unsafe: the path's NUL-terminated copy and the array's buffer to `readlinkat`. Safe: both valid inside their
        // closures; it writes at most `PATH_MAX` bytes, the buffer's size.
        let count = unsafe CString.with(path.span.bytes) { name in
            target.withUnsafeMutableBytes { unsafe Sys.readlinkat(root, name, $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count) }
        }
        guard count >= 0 else { return nil }
        target.removeLast(target.count - count)
        return target
    }

    /// Makes one symbolic link `path` (NUL-terminated, valid) pointing at `target`, in its parent opened without
    /// following links, then its mode and times on the link, its extended attributes and the quarantine through
    /// `O_SYMLINK`.
    ///
    /// - Returns: ``ItemOutcome/skipped`` if something was there and the policy is ``ExistingItemPolicy/skip``;
    ///   ``ItemOutcome/unsupported`` (counted) if the volume has no symbolic links.
    @discardableResult
    func makeSymbolicLink(_ path: UnsafePointer<CChar>, count: Int, target: UnsafePointer<CChar>, metadata: EntryMetadata, attributes blob: RawSpan?) throws(DiskError) -> ItemOutcome {
        // The caller's contract: `path` has `count` bytes and then a NUL, and `target` is NUL-terminated; both valid and
        // unchanged for this call. Every `PathRef` of `path` below is read before this returns (into an error's
        // string, or by the call it's passed to).
        // Unsafe: both strings to `targetStaysInside`. Safe: as above; it only reads them, during the call.
        if options.symbolicLinks == .withinDestination, !(unsafe Self.targetStaysInside(path, count: count, target: target)) {
            // Unsafe: `path` as a `PathRef` (`strlen`, then its bytes). Safe: NUL-terminated; read at once.
            throw .refused("a symbolic link out of the destination: \(unsafe PathRef(cString: path).string)")
        }
        // Unsafe: `path` to `withParent`, which hands the body `name`. Safe: `count` bytes and a NUL, as above; `name`
        // is NUL-terminated (a pointer into `path`, or the whole of it), valid inside the body.
        return try unsafe withParent(of: path, count: count) { directory, name throws(DiskError) -> ItemOutcome in
            // Unsafe: `target` and `name` to `symlinkat`. Safe: both NUL-terminated, valid in this body; read only
            // during the call.
            var created = unsafe Sys.symlinkat(target, directory, name) == 0
            if !created, errno == EEXIST {
                switch options.existingItems {
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error's string.
                case .fail: throw .exists(unsafe PathRef(cString: path).string)
                case .skip: return .skipped
                case .replace:
                    // Unsafe: `name` to `unlinkat`, then `target` and `name` to `symlinkat`. Safe: as for the first
                    // `symlinkat`.
                    created = unsafe unlinkItem(directory, name, flags: 0) == 0 && Sys.symlinkat(target, directory, name) == 0
                }
            }
            guard created else {
                let code = errno
                if Self.isUnsupported(code) {
                    countShortfall(.unsupported)
                    return .unsupported
                }
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error.
                throw .system("symlink", path: unsafe PathRef(cString: path), code: code)
            }
            // Links get 0755 whatever the umask; the archived mode otherwise (umask and special bits as for files).
            let mode = finalMode(metadata.mode, default: 0o755) & 0o777
            if options.quarantine != nil || blob != nil {
                // Unsafe: `name` to `openat`. Safe: NUL-terminated, valid in this body; read only during the call.
                let descriptor = unsafe Sys.openat(directory, name, O_RDONLY | O_SYMLINK | O_CLOEXEC)
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error.
                guard descriptor >= 0 else { throw .system("open", path: unsafe PathRef(cString: path), code: errno) }
                defer { Sys.close(descriptor) }
                // Unsafe (the next two): `path` as a `PathRef`, to `apply` and `applyExtendedAttributes`. Safe:
                // NUL-terminated; each reads the reference only while it runs, inside this call.
                try unsafe quarantine(descriptor, path: PathRef(cString: path))
                if let blob {
                    try unsafe EntryAttributes.applyExtendedAttributes(descriptor, blob, path: PathRef(cString: path), skippingQuarantine: options.quarantine != nil, destination: self)
                }
            }
            var attributes = AttributeList(
                times: metadata.times, owner: finalOwner(metadata.owner), mode: mode != 0o755 ? mode : nil,
                flags: nil
            )
            // Unsafe: `name` to `apply` (`setattrlistat`), and `path` as a `PathRef`. Safe: both NUL-terminated, valid
            // in this body; `name` is read during the call, the reference at once, into the error.
            if unsafe attributes.apply(directory, name) != 0 { throw .system("setattrlist", path: unsafe PathRef(cString: path), code: errno) }
            return .made
        }
    }

    /// Makes `path` another name of the file at `existing`, both inside the destination, following no link in either
    /// path (`AT_SYMLINK_NOFOLLOW_ANY`, `AT_RESOLVE_BENEATH`); a copy of it where the volume refuses the link
    /// (``copyRefusedHardLink(_:to:)``: call it once `existing` is finished).
    package func makeHardLink(_ path: EntryPath, to existing: EntryPath) throws(DiskError) {
        guard !path.isRoot, !existing.isRoot else { throw .unsafePath("") }
        // Unsafe (the next two lines): `CString.with` hands each body a pointer. Safe: NUL-terminated copies of the
        // two paths' bytes (`byteCount` of them before the NUL: an `EntryPath` has none), each valid inside its body;
        // nothing below keeps either.
        try unsafe CString.with(path.bytes) { name throws(DiskError) in
            try unsafe CString.with(existing.bytes) { target throws(DiskError) in
                // Unsafe: `name` to `makeParents`. Safe: `byteCount` bytes and a NUL (above), valid for the call.
                try unsafe makeParents(of: name, count: path.bytes.byteCount)
                // Unsafe: `name` and `target` to `makeHardLink`, then to `copyRefusedHardLink`. Safe: both
                // NUL-terminated and valid for the calls, inside both bodies.
                if try unsafe makeHardLink(name, to: target) == .unsupported {
                    try unsafe copyRefusedHardLink(name, to: target)
                }
            }
        }
    }

    /// One `linkat`, both paths from the destination.
    ///
    /// - Returns: ``ItemOutcome/skipped`` if something was there and the policy is ``ExistingItemPolicy/skip``;
    ///   ``ItemOutcome/unsupported`` if the volume refused the link (`ENOTSUP`: exFAT, FAT; `EMLINK`: the file has as
    ///   many names as it can): nothing is made, for ``copyRefusedHardLink(_:to:)`` once the target is finished.
    @discardableResult
    func makeHardLink(_ path: UnsafePointer<CChar>, to target: UnsafePointer<CChar>) throws(DiskError) -> ItemOutcome {
        // The caller's contract: `path` and `target` are NUL-terminated, valid and unchanged for this call.
        let flags = AT_SYMLINK_NOFOLLOW_ANY | atBeneath
        // Unsafe: both strings to `linkat`. Safe: as above; read only during the call.
        if unsafe Sys.linkat(root, target, root, path, flags) == 0 { return .made }
        var code = errno
        if code == EEXIST {
            switch options.existingItems {
            // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error's string.
            case .fail: throw .exists(unsafe PathRef(cString: path).string)
            case .skip: return .skipped
            case .replace:
                // Unsafe (both on this line): `path` to `unlinkat`, then both strings to `linkat`. Safe:
                // NUL-terminated, the caller's; read only during each call.
                if unsafe unlinkItem(root, path, flags: flags) == 0, unsafe Sys.linkat(root, target, root, path, flags) == 0 { return .made }
                code = errno
            }
        }
        // Not `EPERM` (a locked target, on any volume) or `EXDEV`: those are failures, not the volume's limits.
        if Self.isUnsupported(code) || code == EMLINK { return .unsupported }
        // Unsafe: `path` as a `PathRef` (`strlen`, then its bytes). Safe: NUL-terminated; read at once, into the error.
        throw .system("link", path: unsafe PathRef(cString: path), code: code)
    }

    /// Makes `path` a copy of the file at `target` (both from the destination, NUL-terminated, valid for the call),
    /// for a hard link the volume refused (``makeHardLink(_:to:)`` said ``ItemOutcome/unsupported``). Call it once the
    /// target is finished (after the deferred pass: its extended attributes, ACL, and locking flags are set then).
    ///
    /// For a link to a symbolic link, the copy is another symbolic link with the same target (``copyRefusedLinkToLink(_:to:)``).
    ///
    /// The copy is the target's data and extended attributes (`fcopyfile`, which keeps a compressed file compressed
    /// where the volume compresses), then the options' quarantine, the target's ACL, and its mode, times, owner (as
    /// root), and flags in one `fsetattrlist`, last, so a locked target's copy is locked only when everything is set.
    /// Not `COPYFILE_STAT` or `COPYFILE_SECURITY`: they rewrite the quarantine and lock the copy before it's set
    /// (probed, Disk/RESULTS.md, 2026-11-27). A copy that fails is removed.
    ///
    /// - Returns: ``ItemOutcome/made`` (counted in ``VolumeShortfalls/copiedHardLinks``), or ``ItemOutcome/skipped``
    ///   if something was there and the policy is ``ExistingItemPolicy/skip``.
    @discardableResult
    func copyRefusedHardLink(_ path: UnsafePointer<CChar>, to target: UnsafePointer<CChar>, toLink: Bool = false, made: FileIdentities.Identity? = nil) throws(DiskError) -> ItemOutcome {
        // A link to a symbolic link (tar's): a symbolic link with the same target, as the link would have been.
        if toLink { return try unsafe copyRefusedLinkToLink(path, to: target) }
        // Unsafe (here and below): `path` as a `PathRef` for errors and the calls that report with it. Safe: the
        // caller's NUL-terminated string, valid for this call; every use reads it before this returns.
        let name = unsafe PathRef(cString: path)
        // Unsafe: the two C strings to `openCopySource`. Safe: the caller's, NUL-terminated, valid for the call.
        let (source, info) = try unsafe openCopySource(target, for: name, made: made, operation: "link")
        defer { Sys.close(source) }
        // Unsafe: `path` to `createFile`. Safe: NUL-terminated, valid for the call.
        let copy = try unsafe createFile(root, path, mode: 0o600, path: name)
        if copy < 0 { return .skipped }
        var failure: DiskError?
        do throws(DiskError) {
            if Sys.fcopyfile(source, copy, Int32(COPYFILE_DATA) | Int32(COPYFILE_XATTR)) != 0 { throw .system("copyfile", path: name, code: errno) }
            try quarantine(copy, path: name)
            try Self.copyAccessControlList(from: source, to: copy, path: name)
            var copied = stat()
            guard Sys.fstat(copy, &copied) == 0 else { throw .system("stat", path: name, code: errno) }
            // The target's flags, but the copy's own `UF_COMPRESSED` (clearing it on a compressed copy empties it).
            let compressed = UInt32(UF_COMPRESSED)
            let flags = (info.st_flags & ~compressed) | (copied.st_flags & compressed)
            let times = EntryTimes(
                modification: Timestamp(info.st_mtimespec), creation: Timestamp(info.st_birthtimespec), access: Timestamp(info.st_atimespec)
            )
            var attributes = AttributeList(
                times: times, owner: isRoot ? Owner(user: info.st_uid, group: info.st_gid) : nil, mode: info.st_mode & 0o7777,
                flags: flags != copied.st_flags ? flags : nil
            )
            try apply(&attributes, copy, path: name)
        } catch {
            failure = error
        }
        let closed = Sys.closeChecked(copy)
        if failure == nil, closed != 0 { failure = .system("close", path: name, code: closed) }
        if let failure {
            // Unsafe: `path` to `unlinkat`. Safe: NUL-terminated, valid for the call.
            _ = unsafe Sys.unlinkat(root, path, AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
            throw failure
        }
        countShortfall(.copiedHardLink)
        return .made
    }

    /// Opens the file at `source` (from the destination) to be copied to `name`, and its `stat`: a file (else
    /// `ENOTSUP` from `operation`), and the one the extraction made there when its writer recorded that (`made`).
    private func openCopySource(_ source: UnsafePointer<CChar>, for name: PathRef, made: FileIdentities.Identity?, operation: String) throws(DiskError) -> (Int32, stat) {
        // Unsafe: `source` to `openat`. Safe: the caller's NUL-terminated string; read only during the call.
        // Non-blocking: a FIFO the user had at the path opens at once (and is refused below) instead of waiting for a
        // writer; a regular file reads the same.
        let descriptor = unsafe Sys.openat(root, source, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC | openBeneath)
        // Unsafe: `source` as a `PathRef`. Safe: NUL-terminated; read at once, into the error.
        guard descriptor >= 0 else { throw .system("open", path: unsafe PathRef(cString: source), code: errno) }
        var info = stat()
        do throws(DiskError) {
            // Unsafe: as above.
            guard Sys.fstat(descriptor, &info) == 0 else { throw .system("stat", path: unsafe PathRef(cString: source), code: errno) }
            // Only a file has more than one name, or is copied.
            guard info.st_mode & S_IFMT == S_IFREG else { throw .system(operation, path: name, code: ENOTSUP) }
            // The file the extraction made there (when its writer recorded it), not another put at its path since.
            if let made, made.device != info.st_dev || made.inode != info.st_ino {
                // Unsafe: as above.
                throw .refused("\(unsafe PathRef(cString: source).string) was replaced after it was written: not copied to \(name.string)")
            }
        } catch {
            Sys.close(descriptor)
            throw error
        }
        return (descriptor, info)
    }

    /// Makes `path` a copy of the file at `source` (both from the destination, NUL-terminated, valid for the call): a
    /// file copy (``Planner/fileCopy(_:ofPath:metadata:tag:)``), made after the writers, before the hard links.
    ///
    /// The copy is created as a file is (``DestinationOptions/existingItems`` applies to it), then gets the source's
    /// data (`fcopyfile`'s `COPYFILE_DATA`: not its extended attributes or ACL, as unrar copies only the data), the
    /// options' quarantine, and `metadata`'s mode, times, owner (as root), and flags in one `fsetattrlist`, last. A copy
    /// that fails is removed.
    ///
    /// - Returns: ``ItemOutcome/made``, or ``ItemOutcome/skipped`` if something was there and the policy is
    ///   ``ExistingItemPolicy/skip``.
    func makeFileCopy(_ path: UnsafePointer<CChar>, of source: UnsafePointer<CChar>, metadata: EntryMetadata, made: FileIdentities.Identity?) throws(DiskError) -> ItemOutcome {
        // Unsafe: `path` as a `PathRef`, and both C strings to `openCopySource`. Safe: the caller's NUL-terminated
        // strings, valid for this call; every use reads them before this returns.
        let name = unsafe PathRef(cString: path)
        let (input, _) = try unsafe openCopySource(source, for: name, made: made, operation: "copyfile")
        defer { Sys.close(input) }
        let final = finalMode(metadata.mode, default: 0o644)
        let creation = creationMode(final)
        // Unsafe: `path` to `createFile`. Safe: NUL-terminated, valid for the call.
        let copy = try unsafe createFile(root, path, mode: creation, path: name)
        if copy < 0 { return .skipped }
        var failure: DiskError?
        do throws(DiskError) {
            if Sys.fcopyfile(input, copy, Int32(COPYFILE_DATA)) != 0 { throw .system("copyfile", path: name, code: errno) }
            var attributes = attributes(metadata, mode: final, created: createdMode(creation), compressed: false)
            try finish(copy, attributes: &attributes, path: name)
        } catch {
            failure = error
        }
        let closed = Sys.closeChecked(copy)
        if failure == nil, closed != 0 { failure = .system("close", path: name, code: closed) }
        if let failure {
            // Unsafe: `path` to `unlinkat`. Safe: NUL-terminated, valid for the call.
            _ = unsafe Sys.unlinkat(root, path, AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
            throw failure
        }
        return .made
    }

    /// Copies an open file's extended ACL (if it has one) to another.
    private static func copyAccessControlList(from source: Int32, to target: Int32, path: PathRef) throws(DiskError) {
        #if !canImport(Darwin)
        return // Linux: no extended ACLs (and Disk set none on the source).
        #else
        // Unsafe: `acl_get_fd_np` returns a new ACL or `nil`. Safe: checked for `nil`; freed once, by the `defer`.
        guard let acl = unsafe acl_get_fd_np(source, ACL_TYPE_EXTENDED) else { return }
        // Unsafe: frees the ACL. Safe: the one just read, freed once, after its last use.
        defer { unsafe acl_free(UnsafeMutableRawPointer(acl)) }
        // Unsafe: the ACL to `aclSet`. Safe: live until the `defer` above.
        if unsafe Sys.aclSet(target, acl) != 0 { throw .system("acl_set", path: path, code: errno) }
        #endif
    }

    /// A refused hard link to a symbolic link at `target`: a symbolic link at `path` with the same target (counted in
    /// ``VolumeShortfalls/copiedHardLinks``).
    func copyRefusedLinkToLink(_ path: UnsafePointer<CChar>, to target: UnsafePointer<CChar>) throws(DiskError) -> ItemOutcome {
        // The caller's contract: both NUL-terminated, valid for the call.
        var buffer = InlineArray<1025, CChar>(repeating: 0)
        var span = buffer.mutableSpan
        // Unsafe: `target` (its length) to `withParent`, its name and the buffer to `readlinkat`. Safe: NUL-terminated;
        // the buffer's 1,025 bytes, of which `readlinkat` writes at most 1,024, leaving the NUL.
        let length = try unsafe withParent(of: target, count: strlen(target)) { directory, name throws(DiskError) -> Int in
            span.withUnsafeMutableBufferPointer { unsafe Sys.readlinkat(directory, name, $0.baseAddress!, 1_024) }
        }
        Sys.countOther()
        // Unsafe: `target` as a `PathRef`. Safe: NUL-terminated; read at once, into the error.
        guard length >= 0 else { throw .system("readlink", path: unsafe PathRef(cString: target), code: errno) }
        // Unsafe: the target text (NUL-terminated by the zeros after `length`) and `path` to `makeSymbolicLink`. Safe:
        // both valid for the call.
        let outcome = try span.withUnsafeMutableBufferPointer { text throws(DiskError) -> ItemOutcome in
            try unsafe makeSymbolicLink(path, count: strlen(path), target: text.baseAddress!, metadata: EntryMetadata(), attributes: nil)
        }
        if outcome == .made { countShortfall(.copiedHardLink) }
        return outcome
    }

    /// Whether `code` says the volume doesn't support the call (`ENOTSUP` and `EOPNOTSUPP` differ on Darwin).
    @inline(__always)
    static func isUnsupported(_ code: Int32) -> Bool {
        code == ENOTSUP || code == EOPNOTSUPP
    }

    /// The smallest first write of `com.apple.ResourceFork` exFAT and FAT take (probed: 285 bytes fail `EINVAL`, 286
    /// work, and appends after it work). A Resource Manager fork is at least a 256-byte header and a 30-byte map.
    static var smallestResourceFork: Int { 286 }

    /// Whether a failed `fsetxattr` of a resource fork of `size` bytes is the volume's shortfall
    /// (``VolumeShortfalls/filesWithoutResourceForks``) rather than a failure: the volume refuses extended attributes
    /// (`ENOTSUP`, `EOPNOTSUPP`), or a fork under ``smallestResourceFork`` (`EINVAL`: exFAT, FAT).
    static func refusesResourceFork(_ code: Int32, size: Int) -> Bool {
        isUnsupported(code) || (code == EINVAL && size < smallestResourceFork)
    }

    /// Counts a file made without its resource fork (the caller removed what was set of it).
    func resourceForkRefused() {
        countShortfall(.withoutResourceFork)
    }

    /// Makes a FIFO or (as root, with ``DestinationOptions/allowsDevices``) a device.
    ///
    /// - Returns: ``ItemOutcome/skipped`` if a device was skipped (not root) or something was there and the policy is
    ///   ``ExistingItemPolicy/skip``; ``ItemOutcome/unsupported`` (counted) if the volume can't hold it (FAT's FIFOs).
    @discardableResult
    package func makeSpecialFile(_ path: EntryPath, _ kind: SpecialFileKind, metadata: EntryMetadata = .init()) throws(DiskError) -> ItemOutcome {
        guard !path.isRoot else { throw .unsafePath("") }
        // Unsafe: `CString.with` hands the body a pointer. Safe: its NUL-terminated copy of the path's bytes
        // (`byteCount` of them before the NUL: an `EntryPath` has none), valid inside the body, which keeps nothing.
        return try unsafe CString.with(path.bytes) { name throws(DiskError) -> ItemOutcome in
            // Unsafe: `name` to `makeParents`. Safe: `byteCount` bytes and a NUL (above), valid for the call.
            try unsafe makeParents(of: name, count: path.bytes.byteCount)
            // Unsafe: `name` to `makeSpecialFile`. Safe: the same string, valid for the call.
            return try unsafe makeSpecialFile(name, count: path.bytes.byteCount, kind, metadata: metadata)
        }
    }

    func makeSpecialFile(_ path: UnsafePointer<CChar>, count: Int, _ kind: SpecialFileKind, metadata: EntryMetadata) throws(DiskError) -> ItemOutcome {
        // The caller's contract: `path` has `count` bytes and then a NUL, valid and unchanged for this call. Every
        // `PathRef` of it below is read before this returns (into an error).
        if case .fifo = kind {} else {
            // Unsafe: `path` as a `PathRef` (`strlen`, then its bytes). Safe: NUL-terminated; read at once.
            guard options.allowsDevices else { throw .refused("a device: \(unsafe PathRef(cString: path).string)") }
            guard isRoot else { return .skipped }
        }
        let mode = finalMode(metadata.mode, default: 0o644)
        // Unsafe: `path` to `withParent`, which hands the body `name`. Safe: `count` bytes and a NUL, as above; `name`
        // is NUL-terminated (a pointer into `path`, or the whole of it), valid inside the body.
        return try unsafe withParent(of: path, count: count) { directory, name throws(DiskError) -> ItemOutcome in
            func make() -> Int32 {
                // Unsafe (the three calls): `name` to `mkfifoat` or `mknodat`. Safe: NUL-terminated, valid in the
                // body, where `make` is called; read only during the call.
                switch kind {
                case .fifo: unsafe Sys.mkfifoat(directory, name, mode & 0o777)
                case let .characterDevice(device): unsafe Sys.mknodat(directory, name, S_IFCHR | (mode & 0o777), dev_t(truncatingIfNeeded: device))
                case let .blockDevice(device): unsafe Sys.mknodat(directory, name, S_IFBLK | (mode & 0o777), dev_t(truncatingIfNeeded: device))
                }
            }
            var result = make()
            if result != 0, errno == EEXIST {
                switch options.existingItems {
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error's string.
                case .fail: throw .exists(unsafe PathRef(cString: path).string)
                case .skip: return .skipped
                // Unsafe: `name` to `unlinkat`. Safe: NUL-terminated, valid in this body; read only during the call.
                case .replace: if unsafe unlinkItem(directory, name, flags: 0) == 0 { result = make() }
                }
            }
            guard result == 0 else {
                let code = errno
                if Self.isUnsupported(code) {
                    countShortfall(.unsupported)
                    return .unsupported
                }
                // Unsafe: `path` as a `PathRef`. Safe: NUL-terminated; read at once, into the error.
                throw .system("mknod", path: unsafe PathRef(cString: path), code: code)
            }
            var attributes = AttributeList(
                times: metadata.times, owner: finalOwner(metadata.owner), mode: mode != createdMode(mode) ? mode : nil,
                flags: nil
            )
            // Unsafe: `name` to `apply` (`setattrlistat`), and `path` as a `PathRef`. Safe: both NUL-terminated, valid
            // in this body; `name` is read during the call, the reference at once, into the error.
            if unsafe attributes.apply(directory, name) != 0 { throw .system("setattrlist", path: unsafe PathRef(cString: path), code: errno) }
            return .made
        }
    }

    /// What's at a path, for a client's own policies (NativeZip's freshen, update, and "replace?" questions).
    public struct ExistingItem: Sendable, Hashable {
        public enum Kind: Sendable, Hashable { case file, directory, symbolicLink, other }
        public var kind: Kind
        public var size: Int
        public var modification: Timestamp
    }

    /// The item at `path`, not following a link at its end or anywhere before it, or `nil` if there's none.
    ///
    /// - Throws: ``DiskError/escapesDestination(_:)`` if the path goes through a link.
    public func existingItem(at path: EntryPath) throws(DiskError) -> ExistingItem? {
        // Unsafe: `CString.with` hands the body a pointer. Safe: its NUL-terminated copy of the path's bytes (just a NUL
        // for the destination itself), valid inside the body, which keeps nothing.
        try unsafe CString.with(path.bytes) { name throws(DiskError) -> ExistingItem? in
            var info = stat()
            // Unsafe (the next two lines): a C string to `fstatat`, which fills `info`. Safe: a literal's, or `name`
            // (NUL-terminated, valid in this body); `info` is a local `stat`.
            let result = path.isRoot
                ? unsafe Sys.fstatat(root, ".", &info, 0)
                : unsafe Sys.fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY | atBeneath)
            if result != 0 {
                if errno == ENOENT { return nil }
                // Unsafe: `name` as a `PathRef`. Safe: NUL-terminated, valid in this body; read at once, into the error.
                throw .system("stat", path: unsafe PathRef(cString: name), code: errno)
            }
            let kind: ExistingItem.Kind = switch info.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symbolicLink
            default: .other
            }
            return ExistingItem(
                kind: kind, size: Int(info.st_size),
                modification: Timestamp(seconds: Int64(info.st_mtimespec.tv_sec), nanoseconds: UInt32(info.st_mtimespec.tv_nsec))
            )
        }
    }
}

/// A symbolic link's target followed from the link's directory as the kernel follows it, a component at a time: `..`
/// climbs, and a component that names another symbolic link (one the plan makes, or one already in the destination:
/// the caller looks each up) is replaced by that link's target. Checked lexically, a chain escapes (`a/b -> ..`, then
/// `a/escape -> b/..`: each stays inside alone, and `a/escape` is the destination's parent).
///
/// ```swift
/// var resolution = LinkResolution(link: path, target: target)
/// while case .lookUp = resolution.next() {
///     if let next = linkTarget(at: resolution.resolved) { resolution.follow(next) }
/// }
/// ```
struct LinkResolution {
    enum Step {
        /// Followed to the end, inside the destination.
        case inside
        /// It climbs above the destination, or reaches an absolute (or empty) target, or follows more links than the
        /// kernel would (`MAXSYMLINKS`).
        case outside
        /// The last component of ``resolved`` is new: look it up, and ``follow(_:)`` it if it's a link.
        case lookUp
    }

    /// The path reached so far, from the destination (components joined by `/`).
    private(set) var resolved: [UInt8]
    /// The components still to follow, the next last.
    private var pending: [[UInt8]] = []
    private var substitutions = 0
    private var leaves = false

    /// A link at `link` (a path from the destination) to `target`.
    init(link: [UInt8], target: [UInt8]) {
        resolved = link.lastIndex(of: 0x2F).map { Array(link[..<$0]) } ?? []
        leaves = target.isEmpty || target.first == 0x2F
        push(target)
    }

    /// The next step.
    mutating func next() -> Step {
        if leaves { return .outside }
        while let component = pending.popLast() {
            if component == [0x2E] { continue }
            if component == [0x2E, 0x2E] {
                guard !resolved.isEmpty else { return .outside }
                dropLastComponent()
                continue
            }
            if !resolved.isEmpty { resolved.append(0x2F) }
            resolved.append(contentsOf: component)
            // Longer than a path can be: the kernel wouldn't resolve it either; refused rather than looked up.
            if resolved.count >= Int(PATH_MAX) { return .outside }
            return .lookUp
        }
        return .inside
    }

    /// The component just looked up is a symbolic link to `target`: followed from the directory it's in.
    mutating func follow(_ target: [UInt8]) {
        substitutions += 1
        if substitutions > Int(MAXSYMLINKS) || target.isEmpty || target.first == 0x2F {
            leaves = true
            return
        }
        dropLastComponent()
        push(target)
    }

    private mutating func push(_ target: [UInt8]) {
        for component in target.split(separator: 0x2F).reversed() {
            pending.append(Array(component))
        }
    }

    private mutating func dropLastComponent() {
        if let slash = resolved.lastIndex(of: 0x2F) {
            resolved.removeLast(resolved.count - slash)
        } else {
            resolved.removeAll(keepingCapacity: true)
        }
    }
}
