#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An item on its way out of a staging directory: renamed to a name where nothing is, whatever keeps its owner from that
/// lifted for the rename and put back when this goes, wherever the item is by then. That's what an archive gave it: a lock
/// (`uchg`, `uappnd`), a mode without writing (a folder's `..` changes with its parent), and an ACL that denies deleting it,
/// as those of a home folder's folders do.
struct ItemMove: ~Copyable {
    /// The item's directory. (Both descriptors are the caller's, and stay open longer than this lives.)
    private let directory: Int32
    private let target: Int32
    /// The spelling the item is renamed through: the caller's, unless the volume finds it only through another.
    private var name: [UInt8]
    private var hasTriedSpellings = false
    private var hasTriedLifting = false
    private var lifted: LiftedLocks?

    init(_ name: [UInt8], in directory: Int32, to target: Int32) {
        self.directory = directory
        self.target = target
        self.name = name
    }

    /// Renames the item to `candidate`, for as many as it takes.
    ///
    /// - Returns: 0, or what failed (`EEXIST`: the name is taken).
    mutating func rename(to candidate: String) -> Int32 {
        var code = attempt(name, candidate)
        if code == ENOENT, !hasTriedSpellings {
            // FAT lists an item made under a composed name decomposed, but renames it only through the spelling that made it
            // (`stat` finds either): the other normalizations, whichever attempt first gets here (a taken name fails before
            // the source is looked up: `EEXIST` first, `ENOENT` at `NAME 2`). The one that works is kept for those after.
            hasTriedSpellings = true
            for spelling in Destination.otherSpellings(of: name) {
                code = attempt(spelling, candidate)
                if code != ENOENT {
                    name = spelling
                    break
                }
            }
        }
        if code == EPERM || code == EACCES, !hasTriedLifting {
            hasTriedLifting = true
            lifted = LiftedLocks(of: name, in: directory)
            if lifted != nil { code = attempt(name, candidate) }
        }
        return code
    }

    private func attempt(_ from: [UInt8], _ to: String) -> Int32 {
        // Unsafe: two C strings to `renameExclusively`. Safe: `CString.with`'s NUL-terminated copy of the item's name and
        // `withCString`'s of the new one, each valid inside its closure; the call is in both.
        unsafe CString.with(from.span.bytes) { from in
            to.withCString { unsafe Destination.renameExclusively(directory, from, target, $0) == 0 ? 0 : errno }
        }
    }
}

/// What keeps an item from being renamed by its owner, lifted while this lives: its locking flags, its ACL, and, of a
/// folder, a mode without writing. Put back through the item's descriptor, so whatever its name is then.
struct LiftedLocks: ~Copyable {
    private let descriptor: Int32
    private let closesDescriptor: Bool
    private var flags: UInt32?
    private var mode: mode_t?
    private var accessControlList: AccessControlList?

    /// The flags that stop a rename (`EPERM`): `UF_IMMUTABLE`, `UF_APPEND`, and `SF_IMMUTABLE`, `SF_APPEND` (only root lifts
    /// those).
    private static var locks: UInt32 { UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) }

    /// Of an open item, the caller's descriptor; `nil` if there's nothing to lift (or it can't be).
    init?(_ descriptor: Int32) {
        self.init(descriptor, closesDescriptor: false, mode: nil)
    }

    /// Of the item `name` in `directory` (itself, not what a link points to); `nil` as above.
    init?(of name: [UInt8], in directory: Int32) {
        let flags = O_RDONLY | O_SYMLINK | O_CLOEXEC
        // Unsafe (each call below): the name to `openat`, `fstatat` (which fills `info`), and `fchmodat`. Safe:
        // `CString.with`'s NUL-terminated copy, valid inside the body; `info` is a local.
        let opened: (descriptor: Int32, mode: mode_t?) = unsafe CString.with(name.span.bytes) { name in
            let descriptor = unsafe Sys.openat(directory, name, flags)
            guard descriptor < 0, errno == EACCES else { return (descriptor, nil) }
            // Not even its owner may read it: that lent too, for the descriptor.
            var info = stat()
            guard unsafe Sys.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT != S_IFLNK else { return (-1, nil) }
            let mode = info.st_mode & 0o7777
            guard unsafe Sys.fchmodat(directory, name, mode | S_IRUSR | S_IWUSR, AT_SYMLINK_NOFOLLOW) == 0 else { return (-1, nil) }
            let again = unsafe Sys.openat(directory, name, flags)
            if again < 0 { _ = unsafe Sys.fchmodat(directory, name, mode, AT_SYMLINK_NOFOLLOW) }
            return (again, mode)
        }
        guard opened.descriptor >= 0 else { return nil }
        self.init(opened.descriptor, closesDescriptor: true, mode: opened.mode)
    }

    private init?(_ descriptor: Int32, closesDescriptor: Bool, mode lent: mode_t?) {
        self.descriptor = descriptor
        self.closesDescriptor = closesDescriptor
        mode = lent
        var info = stat()
        if Sys.fstat(descriptor, &info) == 0 {
            // The flags first: a locked item's ACL and mode can't be changed.
            if info.st_flags & Self.locks != 0, Sys.fchflags(descriptor, info.st_flags & ~Self.locks) == 0 { flags = info.st_flags }
            if let list = AccessControlList(of: descriptor), AccessControlList.remove(from: descriptor) { accessControlList = consume list }
            if mode == nil, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & S_IWUSR == 0, fchmod(descriptor, info.st_mode & 0o7777 | S_IWUSR) == 0 {
                mode = info.st_mode & 0o7777
            }
        }
        // (With nothing lifted, `deinit` only closes.)
        if flags == nil, mode == nil, accessControlList == nil { return nil }
    }

    deinit {
        if let mode { _ = fchmod(descriptor, mode) }
        accessControlList?.set(on: descriptor)
        if let flags { _ = Sys.fchflags(descriptor, flags) }
        if closesDescriptor { Sys.close(descriptor) }
    }
}

/// An item's ACL, kept to put it back.
///
/// Safe: it owns the library's allocation, freed once when it goes, and hands it only to calls that read it.
@safe
struct AccessControlList: ~Copyable {
    #if canImport(Darwin)
    private let list: acl_t

    /// Of an open item; `nil` if it has none.
    init?(of descriptor: Int32) {
        // Unsafe: `acl_get_fd_np` returns a pointer to an ACL that's the caller's. Safe: checked for `nil`, freed in `deinit`.
        guard let list = unsafe acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return nil }
        unsafe self.list = list
    }

    deinit {
        // Unsafe: frees the ACL. Safe: this value's own, not used after.
        unsafe acl_free(UnsafeMutableRawPointer(list))
    }

    func set(on descriptor: Int32) {
        // Unsafe: the ACL to `acl_set_fd_np`. Safe: alive as long as this value.
        _ = unsafe Sys.aclSet(descriptor, list)
    }

    /// Removes an open item's ACL.
    ///
    /// - Returns: Whether that worked.
    @discardableResult
    static func remove(from descriptor: Int32) -> Bool {
        // Unsafe: `acl_init` returns a pointer to a new, empty ACL; it's given to `acl_set_fd_np` and freed. Safe: checked for
        // `nil`, alive until the `defer`, freed once.
        guard let empty = unsafe acl_init(0) else { return false }
        defer { unsafe acl_free(UnsafeMutableRawPointer(empty)) }
        return unsafe Sys.aclSet(descriptor, empty) == 0
    }
    #else
    // (Linux has none of these.)
    init?(of descriptor: Int32) { nil }
    func set(on descriptor: Int32) {}
    @discardableResult
    static func remove(from descriptor: Int32) -> Bool { false }
    #endif
}
