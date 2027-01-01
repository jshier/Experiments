// Disk's file system calls on Linux: the same `Sys` as Darwin's (`Syscalls.swift`), counted and failed the same way,
// with Darwin's path flags made from Linux's calls (Disk/ARCHITECTURE.md §10).
//
// - A path asked to resolve with no symbolic link anywhere (`O_NOFOLLOW_ANY`, `AT_SYMLINK_NOFOLLOW_ANY`,
//   `RENAME_NOFOLLOW_ANY`) and inside the directory (`*_RESOLVE_BENEATH`) goes through `openat2` with
//   `RESOLVE_NO_SYMLINKS` (any link, the last component's included, is `ELOOP`) and `RESOLVE_BENEATH` (a way out is
//   `EXDEV`, made Disk's `ENOTCAPABLE` here, so it maps to `escapesDestination` and a real cross-device error doesn't).
// - An item by path (`fstatat`, `fchmodat`, the attribute calls) is opened once as itself, `O_PATH | O_NOFOLLOW`, and
//   acted on through that descriptor (`AT_EMPTY_PATH`): a trailing link is the link, `link/` is `ELOOP`, `file/` is
//   `ENOTDIR`, and one inode takes every call.
// - A name to link, unlink, or rename is found in its parent, opened `O_PATH | O_DIRECTORY` the same way; the call
//   then takes the last component, which none of them follows.
// - What Linux can't hold (extended attributes, file flags, ACLs) is refused with `ENOTSUP`, the error Disk already
//   handles for volumes without them.

#if os(Linux)
import CDiskLinux
import Glibc
#if DEBUG
import Synchronization
#endif

// MARK: - Darwin's names, as Disk-private values

/// Darwin's `O_NOFOLLOW_ANY` and `O_RESOLVE_BENEATH`: bits no Linux `O_` flag uses (the highest, `__O_TMPFILE`, is
/// bit 22), which `Sys.openat` strips and asks of `openat2` instead. Never passed to the kernel (`openat2` refuses
/// unknown bits, so a stray one fails loudly).
let O_NOFOLLOW_ANY: Int32 = 0x1000_0000
let O_RESOLVE_BENEATH: Int32 = 0x2000_0000
/// Darwin's `AT_SYMLINK_NOFOLLOW_ANY` and `AT_RESOLVE_BENEATH`: bits no Linux `AT_` flag uses (the highest,
/// `AT_RECURSIVE`, is bit 15), stripped by the `Sys` calls that take them.
let AT_SYMLINK_NOFOLLOW_ANY: Int32 = 0x1000_0000
let AT_RESOLVE_BENEATH: Int32 = 0x2000_0000
/// Darwin's `renameatx_np` flags, with Darwin's values; `Sys.renameatx` makes `renameat2`'s from them.
let RENAME_EXCL: Int32 = 0x4
let RENAME_NOFOLLOW_ANY: Int32 = 0x10
let RENAME_RESOLVE_BENEATH: Int32 = 0x20
/// Darwin's `O_SYMLINK` (open a link itself): Linux's `O_PATH | O_NOFOLLOW`, which `fstat` reads; Disk's uses only
/// read it, clear its flags (none on Linux), or set attributes (refused). Only with plain `openat`: `openat2` refuses
/// `O_PATH` with an access mode other than `O_RDONLY` or with `O_NONBLOCK` (`EINVAL`), so it doesn't combine with the
/// private path flags.
let O_SYMLINK: Int32 = disk_O_PATH | O_NOFOLLOW
/// Darwin's `ENOTCAPABLE` (a path resolved outside the directory): a value past Linux's errno range, which only Disk's
/// wrappers set, from `openat2`'s `EXDEV` under `RESOLVE_BENEATH`.
let ENOTCAPABLE: Int32 = 4_093

// MARK: - Helpers

extension Sys {
    /// The private bits of the `AT_` and `O_` flags (the same values for both).
    @inline(__always)
    static var pathBits: Int32 { O_NOFOLLOW_ANY | O_RESOLVE_BENEATH }

    /// `openat2(directory, path, flags, mode)` resolving no link, and beneath `directory` if `beneath`; -1 with
    /// `errno` set (`ENOTCAPABLE` for a way out; `ENOSYS` before Linux 5.6: refused, never resolved more weakly).
    @inline(__always)
    static func resolve(_ directory: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t, beneath: Bool) -> Int32 {
        let resolve = disk_RESOLVE_NO_SYMLINKS | (beneath ? disk_RESOLVE_BENEATH : 0)
        // `open_how.mode` must be 0 unless the call creates (`O_TMPFILE`'s own bit: the flag includes `O_DIRECTORY`).
        let creates = flags & O_CREAT != 0 || flags & (disk_O_TMPFILE & ~O_DIRECTORY) != 0
        let mode: UInt64 = creates ? UInt64(mode) : 0
        // Unsafe: `path` to `openat2`. Safe: the caller's NUL-terminated string, read only during the call.
        let descriptor = unsafe disk_openat2(directory, path, UInt64(UInt32(bitPattern: flags)), mode, resolve)
        if descriptor < 0, beneath, errno == EXDEV { errno = ENOTCAPABLE }
        return descriptor
    }

    /// The item at `path` in `directory` itself, a trailing link not followed (`O_PATH | O_NOFOLLOW`), resolved as
    /// `resolve` does; for `fstat` and the `AT_EMPTY_PATH` calls. The caller closes it (raw `close`: it isn't one of
    /// the descriptors fault injection records).
    @inline(__always)
    static func openItem(_ directory: Int32, _ path: UnsafePointer<CChar>, beneath: Bool) -> Int32 {
        unsafe resolve(directory, path, disk_O_PATH | O_NOFOLLOW | O_CLOEXEC, 0, beneath: beneath)
    }

    /// `body(item)` on the item `openItem` opens, then closes it, keeping `body`'s `errno`; -1 if it can't be opened.
    @inline(__always)
    static func withItem(_ directory: Int32, _ path: UnsafePointer<CChar>, beneath: Bool, _ body: (Int32) -> Int32) -> Int32 {
        let item = unsafe openItem(directory, path, beneath: beneath)
        guard item >= 0 else { return -1 }
        let result = body(item)
        let code = errno
        _ = Glibc.close(item)
        errno = code
        return result
    }

    /// `body(parent, leaf)` for `path` in `directory`: its last component and the directory holding it, opened
    /// `O_PATH | O_DIRECTORY` with no link followed (and beneath `directory` if `beneath`), or `directory` itself for a
    /// path of one component. The leaf is passed as written (a trailing slash kept). -1 with `errno` set if the parent
    /// can't be opened, or the leaf is `.` or `..` while resolving beneath.
    static func inParent(_ directory: Int32, _ path: UnsafePointer<CChar>, beneath: Bool, _ body: (Int32, UnsafePointer<CChar>) -> Int32) -> Int32 {
        // Unsafe: `strlen` and reads of `path`'s bytes. Safe: the caller's NUL-terminated string, read below its NUL.
        let length = unsafe strlen(path)
        // The leaf starts after the last slash followed by something other than a slash.
        var leaf = 0
        var index = 0
        while index < length {
            if unsafe path[index] == 0x2F, index + 1 < length, unsafe path[index + 1] != 0x2F { leaf = index + 1 }
            index += 1
        }
        if beneath {
            var end = length
            while end > leaf, unsafe path[end - 1] == 0x2F { end -= 1 }
            let count = end - leaf
            // Unsafe: the leaf's first two bytes. Safe: read only where the leaf has them (`count`).
            let first = count >= 1 ? unsafe path[leaf] : 0
            let second = count >= 2 ? unsafe path[leaf + 1] : 0
            if count == 1 && first == 0x2E || count == 2 && first == 0x2E && second == 0x2E {
                errno = ENOTCAPABLE
                return -1
            }
        }
        if leaf == 0 { return unsafe body(directory, path) }
        // The parent: everything before the leaf's slash ("/" for a leaf right after a leading one).
        let parentLength = leaf - 1 == 0 ? 1 : leaf - 1
        let parent: Int32 = withUnsafeTemporaryAllocation(of: CChar.self, capacity: parentLength + 1) { buffer in
            // Unsafe: copies `parentLength` of `path`'s bytes into the buffer and terminates it. Safe: the buffer has
            // `parentLength + 1` elements; `path` has `length > parentLength` readable bytes.
            unsafe buffer.baseAddress!.update(from: path, count: parentLength)
            unsafe buffer[parentLength] = 0
            return unsafe resolve(directory, buffer.baseAddress!, disk_O_PATH | O_DIRECTORY | O_CLOEXEC, 0, beneath: beneath)
        }
        guard parent >= 0 else { return -1 }
        let result = unsafe body(parent, path + leaf)
        let code = errno
        _ = Glibc.close(parent)
        errno = code
        return result
    }

    /// Whether a write past a file's end leaves what's between to be read as zeros, and doesn't write them, as vfat and exFAT do.
    static func leavesGaps(_ descriptor: Int32) -> Bool { VolumeKind(descriptor) == .local }

    /// Whether `descriptor` is on vfat or exFAT, whose missing operations (hard and symbolic links, special files) Linux
    /// answers `EPERM` where Darwin answers `ENOTSUP`.
    static func isFAT(_ descriptor: Int32) -> Bool {
        VolumeKind(descriptor) == .fat
    }

    /// `ENOTSUP` for vfat's and exFAT's `EPERM` (an operation the volume lacks), `code` otherwise.
    static func unsupportedOnFAT(_ code: Int32, _ directory: Int32) -> Int32 {
        code == EPERM && isFAT(directory) ? ENOTSUP : code
    }
}

/// What kind of volume a descriptor is on, by `fstatfs`'s `f_type`: what Linux's capabilities are told from. Local
/// file systems are listed, not network ones (Darwin's `MNT_LOCAL`): anything unlisted (NFS, SMB, FUSE, and the cluster
/// file systems several machines share, Lustre, GPFS, OCFS2, GFS2, BeeGFS) is `.other`, where staging isn't swept
/// (another machine's live work could be there) and inode numbers aren't trusted to stay with a file.
enum VolumeKind: Equatable {
    /// vfat, exFAT: case-insensitive; no links, special files, or owners.
    case fat
    /// A disk file system of this machine (or a memory one).
    case local
    /// Anything else, or a volume that can't be asked.
    case other

    init(_ descriptor: Int32) {
        let type = disk_file_system_type(descriptor)
        guard type >= 0 else {
            self = .other
            return
        }
        switch type & 0xFFFF_FFFF {
        // `<linux/magic.h>` (and ZFS's, bcachefs's).
        case 0x4D44, 0x2011_BAB0: self = .fat // MSDOS_SUPER_MAGIC (vfat), EXFAT_SUPER_MAGIC
        case 0xEF53, 0x5846_5342, 0x9123_683E, 0x0102_1994, 0x794C_7630, 0xF2F5_2010, 0x2FC1_2FC1, 0xCA45_1A4E, 0x3153_464A,
             0x5265_4973, 0x7366_746E, 0x5346_544E, 0x482B, 0x8584_58F6:
            // ext2/3/4, XFS, Btrfs, tmpfs, overlayfs, F2FS, ZFS, bcachefs, JFS, ReiserFS, ntfs3 (its own number,
            // `fs/ntfs3/super.c`), the old NTFS driver's (before Linux 6.9), HFS+, ramfs.
            self = .local
        default: self = .other
        }
    }
}

// MARK: - The calls

/// The wrapped calls, Linux's (Darwin's: `Syscalls.swift`). Each takes C strings and buffers the caller keeps valid for
/// the call. Unsafe throughout: each passes the caller's pointers on to the call, which reads or writes them only
/// during it.
enum Sys {
    @inline(__always)
    static func openat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
        if enterSyscall(.openat) { return -1 }
        let asked = flags & pathBits
        let descriptor = if asked == 0 {
            // Unsafe: `path` to `openat`. Safe: the caller's NUL-terminated string, read only during the call.
            unsafe Glibc.openat(directory, path, flags, mode)
        } else {
            // Unsafe: as above, through `openat2`.
            unsafe resolve(directory, path, flags & ~pathBits, mode, beneath: asked & O_RESOLVE_BENEATH != 0)
        }
        #if DEBUG
        SyscallFaults.recordOpen(descriptor)
        #endif
        return descriptor
    }

    @inline(__always)
    static func close(_ descriptor: Int32) {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        _ = Glibc.close(descriptor)
    }

    @inline(__always)
    static func closeChecked(_ descriptor: Int32) -> Int32 {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        return Glibc.close(descriptor) == 0 ? 0 : errno
    }

    @inline(__always)
    static func pwrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pwrite) { return -1 }
        // Unsafe: `bytes` to `pwrite`. Safe: the caller's `count` readable bytes, read only during the call.
        return unsafe Glibc.pwrite(descriptor, bytes, count, off_t(offset))
    }

    /// Never called: holes are filled and punched on APFS alone (``holeBlockSize(_:)`` is 0).
    @inline(__always)
    static func pwritev(_ descriptor: Int32, _ buffers: UnsafePointer<iovec>, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pwritev) { return -1 }
        // Unsafe: `buffers` to `pwritev`. Safe: the caller's `count` buffers, each readable bytes, read only during the call.
        return unsafe Glibc.pwritev(descriptor, buffers, Int32(count), off_t(offset))
    }

    @inline(__always)
    static func pread(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int, _ offset: Int) -> Int {
        if enterSyscall(.pread) { return -1 }
        // Unsafe: `bytes` to `pread`. Safe: the caller's `count` writable bytes, written only during the call.
        return unsafe Glibc.pread(descriptor, bytes, count, off_t(offset))
    }

    @inline(__always)
    static func read(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int {
        if enterSyscall(.read) { return -1 }
        // Unsafe: `bytes` to `read`. Safe: the caller's `count` writable bytes, written only during the call.
        return unsafe Glibc.read(descriptor, bytes, count)
    }

    @inline(__always)
    static func mkdirat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t) -> Int32 {
        if enterSyscall(.mkdirat) { return -1 }
        // Unsafe: `path` to `mkdirat`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe Glibc.mkdirat(directory, path, mode)
    }

    /// Extended attributes: Linux's take no position and need a namespace (`user.`); Darwin's (`com.apple.*`: forks,
    /// Finder info, quarantine, `decmpfs`) have none there. Refused, `ENOTSUP`, as a volume without them refuses.
    @inline(__always)
    static func setxattr(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>, _ value: UnsafeRawPointer?, _ count: Int, _ options: Int32) -> Int32 {
        if enterSyscall(.setxattr) { return -1 }
        errno = ENOTSUP
        return -1
    }

    @inline(__always)
    static func fsetxattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>, _ value: UnsafeRawPointer?, _ count: Int, _ position: Int, _ options: Int32 = 0) -> Int32 {
        if enterSyscall(.fsetxattr) { return -1 }
        errno = ENOTSUP
        return -1
    }

    @inline(__always)
    static func fgetxattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>, _ value: UnsafeMutableRawPointer?, _ count: Int, _ position: Int, _ options: Int32 = 0) -> Int {
        if enterSyscall(.fgetxattr) { return -1 }
        errno = ENOTSUP
        return -1
    }

    @inline(__always)
    static func fremovexattr(_ descriptor: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        if enterSyscall(.fremovexattr) { return -1 }
        errno = ENOTSUP
        return -1
    }

    /// File flags (`chflags`): Linux has none of Darwin's. No flags is nothing to do; any is `ENOTSUP`.
    @inline(__always)
    static func fchflags(_ descriptor: Int32, _ flags: UInt32) -> Int32 {
        if enterSyscall(.fchflags) { return -1 }
        if flags == 0 { return 0 }
        errno = ENOTSUP
        return -1
    }

    @inline(__always)
    static func symlinkat(_ target: UnsafePointer<CChar>, _ directory: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        if enterSyscall(.symlinkat) { return -1 }
        // Unsafe: `target` and `name` to `symlinkat`. Safe: the caller's NUL-terminated strings, read only during the
        // call.
        if unsafe Glibc.symlinkat(target, directory, name) == 0 { return 0 }
        errno = unsupportedOnFAT(errno, directory)
        return -1
    }

    /// `linkat`; with `AT_SYMLINK_NOFOLLOW_ANY` or `AT_RESOLVE_BENEATH`, each path's parent is resolved that way and the
    /// link made between the leaves (a link source is linked itself, never followed).
    @inline(__always)
    static func linkat(_ fromDirectory: Int32, _ from: UnsafePointer<CChar>, _ toDirectory: Int32, _ to: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        if enterSyscall(.linkat) { return -1 }
        let asked = flags & pathBits
        let flags = flags & ~pathBits
        let result: Int32
        if asked == 0 {
            // Unsafe: `from` and `to` to `linkat`. Safe: the caller's NUL-terminated strings, read only during the call.
            result = unsafe Glibc.linkat(fromDirectory, from, toDirectory, to, flags)
        } else {
            let beneath = asked & AT_RESOLVE_BENEATH != 0
            // Unsafe: the paths and the leaves to `inParent` and `linkat`. Safe: NUL-terminated, each valid for its call.
            result = unsafe inParent(fromDirectory, from, beneath: beneath) { fromParent, fromLeaf in
                unsafe inParent(toDirectory, to, beneath: beneath) { toParent, toLeaf in
                    unsafe Glibc.linkat(fromParent, fromLeaf, toParent, toLeaf, flags)
                }
            }
        }
        if result != 0 { errno = unsupportedOnFAT(errno, toDirectory) }
        return result
    }

    /// `unlinkat`; with the private flags, in the path's parent resolved that way.
    @inline(__always)
    static func unlinkat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        if enterSyscall(.unlinkat) { return -1 }
        let asked = flags & pathBits
        let flags = flags & ~pathBits
        // Unsafe: `path` (and its leaf) to `unlinkat`. Safe: the caller's NUL-terminated string, read only during the
        // call.
        if asked == 0 { return unsafe Glibc.unlinkat(directory, path, flags) }
        return unsafe inParent(directory, path, beneath: asked & AT_RESOLVE_BENEATH != 0) { parent, leaf in
            unsafe Glibc.unlinkat(parent, leaf, flags)
        }
    }

    @inline(__always)
    static func mkfifoat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t) -> Int32 {
        if enterSyscall(.mkfifoat) { return -1 }
        // Unsafe: `path` to `mkfifoat`. Safe: the caller's NUL-terminated string, read only during the call.
        if unsafe Glibc.mkfifoat(directory, path, mode) == 0 { return 0 }
        errno = unsupportedOnFAT(errno, directory)
        return -1
    }

    /// `mknodat`, the device given as Darwin packs it (`major << 24 | minor`, as the archive walkers make it) and passed
    /// to Linux as `makedev(major, minor)`.
    @inline(__always)
    static func mknodat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t, _ device: dev_t) -> Int32 {
        if enterSyscall(.mknodat) { return -1 }
        let device = dev_t(disk_makedev(UInt32(truncatingIfNeeded: device >> 24) & 0xFF, UInt32(truncatingIfNeeded: device) & 0xFF_FFFF))
        // Unsafe: `path` to `mknodat`. Safe: the caller's NUL-terminated string, read only during the call.
        if unsafe Glibc.mknodat(directory, path, mode, device) == 0 { return 0 }
        errno = unsupportedOnFAT(errno, directory)
        return -1
    }

    /// `fstatat`; with the private flags, of the item opened itself (`openItem`), as Darwin's `AT_SYMLINK_NOFOLLOW_ANY`
    /// stats a trailing link itself and refuses any other.
    @inline(__always)
    static func fstatat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ info: inout stat, _ flags: Int32) -> Int32 {
        if enterSyscall(.fstatat) { return -1 }
        let asked = flags & pathBits
        // Unsafe: `path` and a pointer to `info` to `fstatat`. Safe: the caller's NUL-terminated string, read during
        // the call, which writes one `stat` into the caller's `inout` one.
        if asked == 0 { return unsafe Glibc.fstatat(directory, path, &info, flags) }
        // Unsafe: `path` to `withItem`; a pointer to `info` to `fstat`. Safe: as above.
        return unsafe withItem(directory, path, beneath: asked & AT_RESOLVE_BENEATH != 0) { item in unsafe Glibc.fstat(item, &info) }
    }

    @inline(__always)
    static func ftruncate(_ descriptor: Int32, _ size: Int) -> Int32 {
        if enterSyscall(.ftruncate) { return -1 }
        return Glibc.ftruncate(descriptor, off_t(size))
    }

    /// Never called: ``holeBlockSize(_:)`` is 0.
    static func punchHole(_ descriptor: Int32, _ hole: Range<Int>, blockSize: Int) {}

    /// 0: Linux's file systems keep the holes files are written with, so none is punched.
    static func holeBlockSize(_ descriptor: Int32) -> Int { 0 }

    /// Never called: as above.
    static func freeByteCount(_ descriptor: Int32) -> Int { 0 }

    @inline(__always)
    static func fstat(_ descriptor: Int32, _ info: inout stat) -> Int32 {
        if enterSyscall(.fstat) { return -1 }
        // Unsafe: a pointer to `info` to `fstat`. Safe: the call writes one `stat` into the caller's `inout` one.
        return unsafe Glibc.fstat(descriptor, &info)
    }

    /// Darwin's `getattrlistat` for an item's listed name: not asked here, where a name is one spelling.
    static func listedName(of name: [UInt8], in directory: Int32) -> String? { nil }

    /// `renameatx_np` from `renameat2`: `RENAME_EXCL` is `RENAME_NOREPLACE` (whose `EINVAL` on NFS and FUSE becomes
    /// `ENOTSUP`, so callers fall back as they do on Darwin's volumes without it); `RENAME_NOFOLLOW_ANY` and
    /// `RENAME_RESOLVE_BENEATH` resolve both parents that way.
    @inline(__always)
    static func renameatx(_ fromDirectory: Int32, _ from: UnsafePointer<CChar>, _ toDirectory: Int32, _ to: UnsafePointer<CChar>, _ flags: UInt32) -> Int32 {
        if enterSyscall(.renameat) { return -1 }
        let flags = Int32(bitPattern: flags)
        let exclusive = flags & RENAME_EXCL != 0
        let linuxFlags = exclusive ? disk_RENAME_NOREPLACE : 0
        let result: Int32
        if flags & (RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH) == 0 {
            // Unsafe: `from` and `to` to `renameat2`. Safe: the caller's NUL-terminated strings, read only during the
            // call.
            result = unsafe disk_renameat2(fromDirectory, from, toDirectory, to, linuxFlags)
        } else {
            let beneath = flags & RENAME_RESOLVE_BENEATH != 0
            // Unsafe: the paths and leaves to `inParent` and `renameat2`. Safe: NUL-terminated, valid for each call.
            result = unsafe inParent(fromDirectory, from, beneath: beneath) { fromParent, fromLeaf in
                unsafe inParent(toDirectory, to, beneath: beneath) { toParent, toLeaf in
                    unsafe disk_renameat2(fromParent, fromLeaf, toParent, toLeaf, linuxFlags)
                }
            }
        }
        // A volume without `RENAME_NOREPLACE` (some network and FUSE ones) answers `EINVAL`; on a local one `EINVAL` is
        // the rename's own (a directory into itself), kept.
        if result != 0, exclusive, errno == EINVAL, VolumeKind(toDirectory) != .local { errno = ENOTSUP }
        return result
    }

    /// `fcopyfile(source, target, COPYFILE_DATA…)`: the source's data from its start to the target's, by
    /// `copy_file_range` (a clone or a copy in the kernel), or `pread`/`pwrite` where it refuses (another file system,
    /// an old kernel). Extended attributes aren't copied (Linux holds none of Darwin's).
    static func fcopyfile(_ source: Int32, _ target: Int32, _ flags: Int32) -> Int32 {
        if enterSyscall(.fcopyfile) { return -1 }
        var sourceOffset: Int64 = 0
        var targetOffset: Int64 = 0
        while true {
            // Unsafe: pointers to the two offsets to `copy_file_range`. Safe: locals, updated during the call.
            let copied = unsafe disk_copy_file_range(source, &sourceOffset, target, &targetOffset, 1 << 30)
            if copied == 0 { return 0 }
            if copied > 0 { continue }
            if errno == EINTR { continue }
            guard errno == EXDEV || errno == EINVAL || errno == ENOSYS || errno == EOPNOTSUPP || errno == ENOTSUP else { return -1 }
            break
        }
        // Copy what's left (from where `copy_file_range` stopped) through a buffer.
        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        // Unsafe: frees the buffer just allocated. Safe: used only in this function, freed once.
        defer { unsafe buffer.deallocate() }
        while true {
            // Unsafe: `size` bytes of the buffer to `pread`. Safe: allocated above, `size` bytes.
            let read = unsafe Glibc.pread(source, buffer, size, off_t(sourceOffset))
            if read < 0, errno == EINTR { continue }
            if read < 0 { return -1 }
            if read == 0 { return 0 }
            var written = 0
            while written < read {
                // Unsafe: the bytes just read to `pwrite`. Safe: `read` bytes of the buffer were written by `pread`.
                let count = unsafe Glibc.pwrite(target, buffer + written, read - written, off_t(targetOffset) + off_t(written))
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return -1 }
                written += count
            }
            sourceOffset += Int64(read)
            targetOffset += Int64(read)
        }
    }

    @inline(__always)
    static func duplicate(_ descriptor: Int32) -> Int32 {
        if enterSyscall(.other) { return -1 }
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        #if DEBUG
        SyscallFaults.recordOpen(duplicate)
        #endif
        return duplicate
    }

    @inline(__always)
    static func closedir(_ stream: DirectoryStream, descriptor: Int32) {
        countSyscall(.close)
        #if DEBUG
        SyscallFaults.recordClose(descriptor)
        #endif
        // Unsafe: `closedir` on the caller's stream. Safe: the caller's open stream, closed once here and not used after.
        _ = unsafe Glibc.closedir(stream)
    }

    @inline(__always)
    static func countOther() {
        countSyscall(.other)
    }

    /// `fchmodat`; with the private flags, on the item opened itself (`AT_EMPTY_PATH`): a link's mode can't be set on
    /// Linux (`EOPNOTSUPP`, as `fchmodat(AT_SYMLINK_NOFOLLOW)` answers).
    @inline(__always)
    static func fchmodat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ mode: mode_t, _ flags: Int32) -> Int32 {
        let asked = flags & pathBits
        // Unsafe: `path` to `fchmodat`. Safe: the caller's NUL-terminated string, read only during the call.
        if asked == 0 { return unsafe Glibc.fchmodat(directory, path, mode, flags) }
        // Unsafe: `path` to `withItem`. Safe: NUL-terminated, valid for the call.
        return unsafe withItem(directory, path, beneath: asked & AT_RESOLVE_BENEATH != 0) { item in
            var info = stat()
            // Unsafe: a pointer to `info` to `fstat`. Safe: a local `stat` the call fills.
            guard unsafe Glibc.fstat(item, &info) == 0 else { return -1 }
            return chmodItem(item, mode, isLink: info.st_mode & S_IFMT == S_IFLNK)
        }
    }

    /// Whether an `AT_EMPTY_PATH` call's failure is the kernel's, or glibc's, not knowing the flag for that call (before
    /// Linux 6.6 for `fchmodat2`, 5.8 for `utimensat`): then the item is reached through `/proc/self/fd`.
    @inline(__always)
    private static func emptyPathRefused(_ code: Int32) -> Bool {
        code == EINVAL || code == ENOSYS
    }

    /// `/proc/self/fd/ITEM`, NUL-terminated, to `body`: the item itself, for the calls that can't take an `O_PATH`
    /// descriptor (it follows to what was opened, so never a link's: callers check).
    private static func withProcPath(_ item: Int32, _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        // Unsafe: the string's C string to `body`. Safe: valid for the call.
        "/proc/self/fd/\(item)".withCString { unsafe body($0) }
    }

    /// The mode of an item opened as itself (`O_PATH`): `fchmodat(AT_EMPTY_PATH)` where the kernel has `fchmodat2`
    /// (6.6), else `chmod` of `/proc/self/fd/N` (as glibc's own fallback does). A link has no mode on Linux: `EOPNOTSUPP`,
    /// as `fchmodat(AT_SYMLINK_NOFOLLOW)` answers.
    static func chmodItem(_ item: Int32, _ mode: mode_t, isLink: Bool) -> Int32 {
        if isLink {
            errno = EOPNOTSUPP
            return -1
        }
        // Unsafe: an empty literal's C string to `fchmodat`. Safe: static, NUL-terminated.
        if unsafe Glibc.fchmodat(item, "", mode, disk_AT_EMPTY_PATH) == 0 { return 0 }
        guard emptyPathRefused(errno) else { return -1 }
        // Unsafe: the path to `chmod`. Safe: `withProcPath`'s, valid for the call.
        return unsafe withProcPath(item) { unsafe Glibc.chmod($0, mode) }
    }

    /// The times of an item opened as itself: `utimensat(AT_EMPTY_PATH)` (Linux 5.8), else `utimensat` of
    /// `/proc/self/fd/N`; on an older kernel a link's times are left as they are (no call reaches a link itself
    /// through a descriptor there), and that isn't a failure: the link is made, only its time is the extraction's.
    static func setItemTimes(_ item: Int32, _ times: UnsafePointer<timespec>, isLink: Bool) -> Int32 {
        // Unsafe: an empty literal and `times` to `utimensat`. Safe: the literal is static; `times` is the caller's two
        // `timespec`s, read during the call.
        if unsafe Glibc.utimensat(item, "", times, disk_AT_EMPTY_PATH) == 0 { return 0 }
        guard emptyPathRefused(errno) else { return -1 }
        if isLink { return 0 }
        // Unsafe: the path and `times` to `utimensat`. Safe: as above.
        return unsafe withProcPath(item) { unsafe Glibc.utimensat(AT_FDCWD, $0, times, 0) }
    }

    /// `readlinkat`: the target of the link at `path` in `directory`, at most `count` bytes into `buffer`.
    @inline(__always)
    static func readlinkat(_ directory: Int32, _ path: UnsafePointer<CChar>, _ buffer: UnsafeMutablePointer<CChar>, _ count: Int) -> Int {
        // Unsafe: `path` and `buffer` to `readlinkat`. Safe: the caller's NUL-terminated string and `count` writable
        // bytes, used only during the call.
        unsafe Glibc.readlinkat(directory, path, buffer, count)
    }

    /// Owner, mode, and times of the item at `path` in `directory` (opened itself, as `fchmodat` does), or of
    /// `descriptor` (an open file or directory) when `path` is `nil`: what Darwin's `fsetattrlist`/`setattrlistat` set in
    /// one call, here in three on one inode: the owner first (it clears set-ID bits), then the mode (skipped for a
    /// link, which has none on Linux), then the times, last so they stick. `nil` values are left alone. An open
    /// descriptor takes `fchown`, `fchmod`, `futimens` (any kernel); an item by path, opened `O_PATH`, the
    /// `AT_EMPTY_PATH` calls with their fallbacks (`chmodItem`, `setItemTimes`).
    static func setAttributes(
        _ descriptor: Int32, _ path: UnsafePointer<CChar>?, beneath: Bool,
        owner: (user: UInt32, group: UInt32)?, mode: mode_t?, modification: timespec?, access: timespec?
    ) -> Int32 {
        if enterSyscall(.fsetattrlist) { return -1 }
        let omit = timespec(tv_sec: 0, tv_nsec: Int(disk_UTIME_OMIT))
        var times = (access ?? omit, modification ?? omit)
        let setsTimes = modification != nil || access != nil
        guard let path = unsafe path else {
            if let owner, Glibc.fchown(descriptor, owner.user, owner.group) != 0 { return -1 }
            if let mode, Glibc.fchmod(descriptor, mode) != 0 { return -1 }
            guard setsTimes else { return 0 }
            // Unsafe: a pointer to the two `timespec`s (a tuple: contiguous, as the C array) to `futimens`. Safe: a
            // local, read during the call.
            return withUnsafePointer(to: &times) { pointer in
                unsafe pointer.withMemoryRebound(to: timespec.self, capacity: 2) { unsafe Glibc.futimens(descriptor, $0) }
            }
        }
        // Unsafe: `path` to `withItem`. Safe: the caller's NUL-terminated string, read only during the call.
        return unsafe withItem(descriptor, path, beneath: beneath) { item in
            // Unsafe: an empty literal's C string to `fchownat`. Safe: static, NUL-terminated. (`AT_EMPTY_PATH` here
            // since Linux 2.6.39.)
            if let owner, unsafe Glibc.fchownat(item, "", owner.user, owner.group, disk_AT_EMPTY_PATH) != 0 { return -1 }
            guard mode != nil || setsTimes else { return 0 }
            var info = stat()
            // Unsafe: a pointer to `info` to `fstat`. Safe: a local `stat` the call fills.
            guard unsafe Glibc.fstat(item, &info) == 0 else { return -1 }
            let isLink = info.st_mode & S_IFMT == S_IFLNK
            if let mode, !isLink, chmodItem(item, mode, isLink: false) != 0 { return -1 }
            guard setsTimes else { return 0 }
            // Unsafe: a pointer to the two `timespec`s to `setItemTimes`. Safe: a local, read during the call.
            return withUnsafePointer(to: &times) { pointer in
                unsafe pointer.withMemoryRebound(to: timespec.self, capacity: 2) { unsafe setItemTimes(item, $0, isLink: isLink) }
            }
        }
    }
}

// MARK: - Darwin's other names

/// A directory stream, as `opendir`/`fdopendir` return it (`DIR` is opaque in Glibc).
typealias DirectoryStream = OpaquePointer

/// Darwin's `stat` field names, from Linux's.
extension stat {
    var st_mtimespec: timespec { st_mtim }
    var st_atimespec: timespec { st_atim }
    var st_ctimespec: timespec { st_ctim }
    /// No creation time in `stat` (`statx` has one; Linux sets none): zero, which `AttributeList` drops anyway.
    var st_birthtimespec: timespec { timespec() }
    /// File flags: Linux has none of Darwin's.
    var st_flags: UInt32 { 0 }
}

/// Darwin's limit on links followed in one lookup (32), as Linux's kernel counts them (40).
let MAXSYMLINKS: Int32 = 40

/// Darwin's file flags, with Darwin's values: what archives carry and Disk's logic reads. `st_flags` is 0 on Linux and
/// `Sys.fchflags` refuses any, so they're never set.
let UF_NODUMP: Int32 = 0x1
let UF_IMMUTABLE: Int32 = 0x2
let UF_APPEND: Int32 = 0x4
let UF_OPAQUE: Int32 = 0x8
let UF_COMPRESSED: Int32 = 0x20
let UF_TRACKED: Int32 = 0x40
let UF_DATAVAULT: Int32 = 0x80
let UF_HIDDEN: Int32 = 0x8000
let SF_ARCHIVED: Int32 = 0x10000
let SF_IMMUTABLE: Int32 = 0x20000
let SF_APPEND: Int32 = 0x40000
let SF_RESTRICTED: Int32 = 0x80000
let SF_NOUNLINK: Int32 = 0x100000

/// `copyfile`'s flags, with Darwin's values: `Sys.fcopyfile` copies the data whatever they ask.
let COPYFILE_ACL: Int32 = 1 << 0
let COPYFILE_STAT: Int32 = 1 << 1
let COPYFILE_XATTR: Int32 = 1 << 2
let COPYFILE_DATA: Int32 = 1 << 3
let COPYFILE_SECURITY: Int32 = COPYFILE_STAT | COPYFILE_ACL

/// The extended-attribute options Disk passes, with Darwin's values (the calls refuse on Linux whatever they ask).
let XATTR_NOFOLLOW: Int32 = 0x1
let XATTR_SHOWCOMPRESSION: Int32 = 0x20
let XATTR_NOFOLLOW_ANY: Int32 = 0x40

/// The `setattrlistat` options Disk passes, with Darwin's values (`AttributeList` on Linux reads only
/// `FSOPT_RESOLVE_BENEATH`).
let FSOPT_NOFOLLOW: Int32 = 0x1
let FSOPT_NOFOLLOW_ANY: Int32 = 0x800
let FSOPT_RESOLVE_BENEATH: Int32 = 0x1000

/// A small file's bytes (`/proc` and `/etc` files, which report no size: read until the end), at most 64 KiB; `nil` if
/// it can't be opened or read.
func readSmallFile(_ path: String) -> [UInt8]? {
    // Unsafe: the path's C string to `open`. Safe: Swift's temporary, valid for the call.
    let descriptor = unsafe Glibc.open(path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return nil }
    defer { _ = Glibc.close(descriptor) }
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 4_096)
    while bytes.count < 65_536 {
        // Unsafe: the chunk's buffer to `read`. Safe: `chunk.count` writable bytes, written during the call.
        let count = chunk.withUnsafeMutableBytes { unsafe Glibc.read(descriptor, $0.baseAddress!, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { return nil }
        if count == 0 { break }
        bytes.append(contentsOf: chunk[0..<count])
    }
    return bytes
}
#endif
