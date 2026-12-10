import BytesAsync
import Darwin

/// What a destination made differently, or didn't make, because its volume can't hold it: none of it a failure, all of
/// it worth telling the user. Counted per attempt (a directory made as a parent and listed later counts twice).
///
/// On exFAT and FAT (a USB drive, an SD card): hard links become copies, FIFOs aren't made (FAT), flags other than
/// `UF_HIDDEN` and `UF_IMMUTABLE` are dropped; extended attributes and the quarantine are kept (in AppleDouble `._`
/// files). Some network volumes refuse extended attributes outright: their items go unquarantined.
public struct VolumeShortfalls: Sendable, Hashable {
    /// Items made without the options' quarantine: the volume doesn't keep extended attributes there (`setxattr`
    /// fails with `ENOTSUP`), as it couldn't keep the archive's.
    public var unquarantinedItems = 0
    /// Hard links made as copies of their file (with its data, extended attributes, ACL, mode, times, and flags): the
    /// volume has no hard links (`ENOTSUP`: exFAT, FAT), or the file has as many names as it can (`EMLINK`).
    public var copiedHardLinks = 0
    /// Symbolic links, FIFOs, and devices not made: the volume can't hold them (`ENOTSUP`: FAT's FIFOs).
    public var unsupportedItems = 0
    /// Items made without some of their BSD flags: the volume refused them (`EINVAL`, `ENOTSUP`; exFAT and FAT keep
    /// only `UF_HIDDEN` and `UF_IMMUTABLE`).
    public var itemsWithoutFlags = 0

    public init(unquarantinedItems: Int = 0, copiedHardLinks: Int = 0, unsupportedItems: Int = 0, itemsWithoutFlags: Int = 0) {
        self.unquarantinedItems = unquarantinedItems
        self.copiedHardLinks = copiedHardLinks
        self.unsupportedItems = unsupportedItems
        self.itemsWithoutFlags = itemsWithoutFlags
    }

    /// Nothing fell short.
    public var isEmpty: Bool {
        unquarantinedItems == 0 && copiedHardLinks == 0 && unsupportedItems == 0 && itemsWithoutFlags == 0
    }

    /// A sentence for each count that isn't zero, for a command-line tool's standard error or an app's log ("2 hard
    /// links were made as copies: the volume has no hard links"). No period: a tool prefixes its name, an app adds one.
    public var notes: [String] {
        func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) \(number == 1 ? one : many)" }
        var notes: [String] = []
        if unquarantinedItems > 0 {
            notes.append("\(count(unquarantinedItems, "item wasn’t", "items weren’t")) quarantined: the volume doesn’t keep extended attributes")
        }
        if copiedHardLinks > 0 {
            notes.append("\(count(copiedHardLinks, "hard link was made as a copy", "hard links were made as copies")): the volume has no hard links")
        }
        if unsupportedItems > 0 {
            let pronoun = unsupportedItems == 1 ? "it" : "them"
            notes.append("\(count(unsupportedItems, "link or special file wasn’t", "links or special files weren’t")) made: the volume can’t hold \(pronoun)")
        }
        if itemsWithoutFlags > 0 {
            notes.append("\(count(itemsWithoutFlags, "item was made without some of its flags", "items were made without some of their flags")): the volume doesn’t keep them")
        }
        return notes
    }

    /// What `later` counted since `earlier` (one extraction's, from its destination's before and after).
    public static func -(later: Self, earlier: Self) -> Self {
        Self(
            unquarantinedItems: later.unquarantinedItems - earlier.unquarantinedItems,
            copiedHardLinks: later.copiedHardLinks - earlier.copiedHardLinks,
            unsupportedItems: later.unsupportedItems - earlier.unsupportedItems,
            itemsWithoutFlags: later.itemsWithoutFlags - earlier.itemsWithoutFlags
        )
    }

    /// The counters' indexes in ``Destination``'s `RelaxedCounters`.
    enum Kind: Int, CaseIterable {
        case unquarantined, copiedHardLink, unsupported, withoutFlags
    }

    init(counters: RelaxedCounters) {
        self.init(
            unquarantinedItems: counters.value(at: Kind.unquarantined.rawValue),
            copiedHardLinks: counters.value(at: Kind.copiedHardLink.rawValue),
            unsupportedItems: counters.value(at: Kind.unsupported.rawValue),
            itemsWithoutFlags: counters.value(at: Kind.withoutFlags.rawValue)
        )
    }
}

/// What a call that makes a link or a special file did.
package enum ItemOutcome: Equatable {
    case made
    /// Something was there and the policy is ``ExistingItemPolicy/skip``, or a device wasn't made (not root).
    case skipped
    /// The volume can't hold it: a symbolic link or special file not made (counted), or a hard link to copy.
    case unsupported
}

extension Destination {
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
    /// (probed, Writeups/Extraction-Volumes-Plan-2026-11-27.md). A copy that fails is removed.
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
        // Unsafe: `acl_get_fd_np` returns a new ACL or `nil`. Safe: checked for `nil`; freed once, by the `defer`.
        guard let acl = unsafe acl_get_fd_np(source, ACL_TYPE_EXTENDED) else { return }
        // Unsafe: frees the ACL. Safe: the one just read, freed once, after its last use.
        defer { unsafe acl_free(UnsafeMutableRawPointer(acl)) }
        // Unsafe: the ACL to `aclSet`. Safe: live until the `defer` above.
        if unsafe Sys.aclSet(target, acl) != 0 { throw .system("acl_set", path: path, code: errno) }
    }
}

extension Destination {
    /// A refused hard link to a symbolic link at `target`: a symbolic link at `path` with the same target (counted in
    /// ``VolumeShortfalls/copiedHardLinks``).
    func copyRefusedLinkToLink(_ path: UnsafePointer<CChar>, to target: UnsafePointer<CChar>) throws(DiskError) -> ItemOutcome {
        // The caller's contract: both NUL-terminated, valid for the call.
        var buffer = InlineArray<1025, CChar>(repeating: 0)
        var span = buffer.mutableSpan
        // Unsafe: `target` (its length) to `withParent`, its name and the buffer to `readlinkat`. Safe: NUL-terminated;
        // the buffer's 1,025 bytes, of which `readlinkat` writes at most 1,024, leaving the NUL.
        let length = try unsafe withParent(of: target, count: strlen(target)) { directory, name throws(DiskError) -> Int in
            span.withUnsafeMutableBufferPointer { unsafe Darwin.readlinkat(directory, name, $0.baseAddress!, 1_024) }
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
}

extension Timestamp {
    init(_ time: timespec) {
        self.init(seconds: Int64(time.tv_sec), nanoseconds: UInt32(time.tv_nsec))
    }
}
