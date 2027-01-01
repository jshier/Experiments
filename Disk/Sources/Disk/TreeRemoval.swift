#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Removes a directory tree through descriptors, never following a link: each directory opened with `O_NOFOLLOW`
/// relative to its parent, its entries unlinked relative to it. Read-only directories, locking flags, and ACLs
/// (what extracted trees have) are cleared on the way.
///
/// Iterative, with its levels on the heap: a path can be 512 directories deep (``EntryPath`` allows 1,023 bytes), and
/// removals run on a dispatch queue's threads (512 KB stacks), where recursing per level overflowed the stack. At most
/// `descriptorBudget` directories are open at once besides the one it was given (an app's soft limit is 256
/// descriptors): deeper levels close the shallowest open ones, which are opened again from the nearest open ancestor,
/// one component at a time without following links and checked to be the same directory (device and inode), when the
/// removal comes back up to them.
public enum TreeRemoval {
    /// The directories a removal keeps open at once (besides the one it was given): enough that trees as deep as an
    /// archive's usually are never reopen a level, few enough for a process near its descriptor limit.
    package static let defaultDescriptorBudget = 32

    /// Removes `path` (a file, link, or directory tree) and everything in it. Errors are ignored: what can be removed
    /// is.
    public static func remove(_ path: String) {
        path.withCString { name in
            // Unsafe: `withCString`'s pointer to `removeEntry`. Safe: NUL-terminated and valid inside this closure,
            // which `removeEntry` returns within; nothing keeps the pointer.
            _ = unsafe removeEntry(AT_FDCWD, name, budget: defaultDescriptorBudget)
        }
    }

    /// Removes `name` in the directory `parent`.
    static func remove(name: [UInt8], in parent: Int32) {
        // Unsafe: `CString.with`'s pointer to `removeEntry`. Safe: its NUL-terminated copy of `name`, valid inside the
        // body, which `removeEntry` returns within; nothing keeps the pointer.
        _ = unsafe CString.with(name.span.bytes) { unsafe removeEntry(parent, $0, budget: defaultDescriptorBudget) }
    }

    /// Removes the directory open as `directory` (the caller's descriptor, which it closes), named `name` in `parent`:
    /// empties it through that descriptor, then removes `name` only if it's still that directory (same device and
    /// inode), so a directory renamed into its place since is left alone.
    ///
    /// - Parameter descriptorBudget: The most directories open at once below `directory` (at least 1).
    package static func remove(held directory: Int32, name: [UInt8], in parent: Int32, descriptorBudget: Int = defaultDescriptorBudget) {
        var held = stat()
        guard Sys.fstat(directory, &held) == 0, empty(directory, budget: descriptorBudget) else { return }
        // Unsafe: `CString.with`'s NUL-terminated copy of the name, to `removeEmptied`. Safe: valid inside the body.
        _ = unsafe CString.with(name.span.bytes) { unsafe removeEmptied(parent, $0, device: held.st_dev, inode: held.st_ino) }
    }

    /// Removes `name` in `parent` if it's still the directory `device`/`inode` (emptied by the caller), clearing its
    /// flags if they stop that.
    private static func removeEmptied(_ parent: Int32, _ name: UnsafePointer<CChar>, device: dev_t, inode: ino_t) -> Bool {
        // The caller's contract: `name` NUL-terminated, valid for the call.
        var now = stat()
        // Unsafe (the calls below): `name` to `fstatat`, `unlinkat`, and `clearFlags`. Safe: as above; `now` is a local.
        guard unsafe Sys.fstatat(parent, name, &now, AT_SYMLINK_NOFOLLOW) == 0, now.st_dev == device, now.st_ino == inode else { return false }
        if unsafe Sys.unlinkat(parent, name, AT_REMOVEDIR) == 0 { return true }
        unsafe clearFlags(parent, name)
        return unsafe Sys.unlinkat(parent, name, AT_REMOVEDIR) == 0
    }

    /// Clears the flags of `name` in `parent`, and its ACL, which may deny deleting it (the item itself, a link not followed).
    private static func clearFlags(_ parent: Int32, _ name: UnsafePointer<CChar>) {
        // Unsafe: `name` to `openat`. Safe: the caller's NUL-terminated string, valid for this call, read during it.
        let descriptor = unsafe Sys.openat(parent, name, O_RDONLY | O_SYMLINK | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        _ = Sys.fchflags(descriptor, 0)
        AccessControlList.remove(from: descriptor)
        Sys.close(descriptor)
    }

    /// Unlinks `name` in `parent` (not a directory), clearing locking flags or retrying once a read-only parent is
    /// writable.
    private static func unlinkItem(_ parent: Int32, _ name: UnsafePointer<CChar>) -> Bool {
        // The caller's contract: `name` NUL-terminated, valid for the call.
        // Unsafe (the calls below): `name` to `unlinkat` and `clearFlags`. Safe: as above; read only during each.
        if unsafe Sys.unlinkat(parent, name, 0) == 0 { return true }
        guard errno == EPERM || errno == EACCES else { return false }
        unsafe clearFlags(parent, name)
        return unsafe Sys.unlinkat(parent, name, 0) == 0
    }

    /// Opens the directory `name` in `parent` without following a link, making it its owner's first if it can't be
    /// read: -1 with `errno` set if it isn't a directory (or can't be opened).
    private static func openDirectory(_ parent: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
        // The caller's contract: `name` NUL-terminated, valid for the call.
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        // Unsafe (the calls below): `name` to `openat` and `fchmodat`. Safe: as above; read only during each.
        let directory = unsafe Sys.openat(parent, name, flags)
        if directory >= 0 || errno != EACCES { return directory }
        // Unreadable: made the owner's, then opened again. Its flags may refuse that, and can't be cleared through a descriptor.
        if unsafe Sys.fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW) != 0 {
            unsafe clearFlagsUnopened(parent, name)
            _ = unsafe Sys.fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW)
            Sys.countOther()
        }
        Sys.countOther()
        return unsafe Sys.openat(parent, name, flags)
    }

    /// Clears the flags of an item that can't be opened (a link isn't followed).
    private static func clearFlagsUnopened(_ parent: Int32, _ name: UnsafePointer<CChar>) {
        #if canImport(Darwin)
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_FLAGS)
        var flags: UInt32 = 0
        // Unsafe: the name, the list, and the value to `setattrlistat`. Safe: the caller's NUL-terminated string, and two locals, read only
        // during the call; the value is the 4 bytes that the one attribute takes.
        _ = unsafe Sys.setattrlistat(parent, name, &list, &flags, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW))
        #endif
    }

    private static func removeEntry(_ parent: Int32, _ name: UnsafePointer<CChar>, budget: Int) -> Bool {
        // `name` is the caller's NUL-terminated string, valid until this returns.
        // Unsafe (the calls below): `name` to `unlinkItem`, `openDirectory`, and `removeEmptied`. Safe: as above; none
        // keeps it.
        if unsafe unlinkItem(parent, name) { return true }
        let directory = unsafe openDirectory(parent, name)
        guard directory >= 0 else { return false }
        defer { Sys.close(directory) }
        var info = stat()
        guard Sys.fstat(directory, &info) == 0, empty(directory, budget: budget) else { return false }
        return unsafe removeEmptied(parent, name, device: info.st_dev, inode: info.st_ino)
    }

    // MARK: Emptying a tree

    /// A directory being emptied: open (with a stream while it's listed) or closed to stay within the budget.
    // Safe: its stream pointer is `fdopendir`'s, used only by `empty` and its helpers while the stream is open, and
    // cleared when `close` closes it.
    @safe
    private struct Level {
        /// Its descriptor (the stream's, once it has one), or -1 while it's closed.
        var descriptor: Int32
        var stream: DirectoryStream?
        /// Its name in its parent: bytes of `names` (empty for the top).
        var nameStart: Int
        var nameCount: Int
        var device: dev_t
        var inode: ino_t
        /// This listing's entries read so far, and of those removed: a level opened again skips the ones it kept.
        var consumed = 0
        var removed = 0

        init(descriptor: Int32, nameStart: Int, nameCount: Int, device: dev_t, inode: ino_t) {
            self.descriptor = descriptor
            // Unsafe: stores a `nil` pointer. Safe: nothing to point at until `listing` makes the stream.
            unsafe stream = nil
            self.nameStart = nameStart
            self.nameCount = nameCount
            self.device = device
            self.inode = inode
        }

        /// Whether it has a stream (it's being listed).
        var isListed: Bool {
            // Unsafe: reads the optional pointer. Safe: only whether it's `nil`.
            unsafe stream != nil
        }
    }

    /// Empties the open directory `directory` (made writable, its flags cleared). The caller keeps (and closes)
    /// `directory`.
    ///
    /// - Returns: `false` if it couldn't be listed at all; `true` otherwise (whatever couldn't be removed stays).
    package static func empty(_ directory: Int32, budget: Int) -> Bool {
        let budget = max(1, budget)
        var info = stat()
        guard Sys.fstat(directory, &info) == 0 else { return false }
        // A descriptor of its own for the stream (`closedir` closes it).
        let own = Sys.duplicate(directory)
        guard own >= 0 else { return false }
        var levels = [Level(descriptor: own, nameStart: 0, nameCount: 0, device: info.st_dev, inode: info.st_ino)]
        var names: [UInt8] = []
        var open = 0 // Levels open below the top one.
        guard listing(&levels[0]) else {
            close(&levels[0], open: &open)
            return false
        }
        while let top = levels.indices.last {
            if !levels[top].isListed {
                // Closed for the budget, or never listed: (re)opened, its kept entries skipped.
                guard reopen(top, &levels, names: names, open: &open, budget: budget), listing(&levels[top]) else {
                    // Out of reach (gone, or another directory there now): its subtree is left.
                    discard(from: top, &levels, &names, open: &open)
                    continue
                }
            }
            // Unsafe: `readdir` on the level's stream. Safe: open (just above, or kept open); the entry is the stream's,
            // valid until the next `readdir`, `rewinddir`, or `closedir` on it, and used only in this iteration.
            guard let entry = unsafe readdir(levels[top].stream!) else {
                if levels[top].removed > 0 {
                    // Removing entries while reading can skip some: read it again until a pass removes nothing.
                    // Unsafe: `rewinddir` on the stream. Safe: still open; no entry of it is held.
                    unsafe rewinddir(levels[top].stream!)
                    levels[top].consumed = 0
                    levels[top].removed = 0
                    continue
                }
                guard top > 0 else { break }
                let finished = levels[top]
                let parent = top - 1
                if levels[parent].descriptor < 0 {
                    // Its parent is needed to remove it, and was closed for the budget: its `..`, if that's still the
                    // same directory (one call, where walking down from an open ancestor takes one per level).
                    // Unsafe: a literal's C string to `openat`. Safe: NUL-terminated, read only during the call.
                    let up = unsafe Sys.openat(finished.descriptor, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                    var upInfo = stat()
                    if up >= 0, Sys.fstat(up, &upInfo) == 0, upInfo.st_dev == levels[parent].device, upInfo.st_ino == levels[parent].inode {
                        levels[parent].descriptor = up
                        open += 1
                    } else if up >= 0 {
                        Sys.close(up)
                    }
                }
                close(&levels[top], open: &open)
                levels.removeLast()
                // Otherwise opened again from the nearest open ancestor (its listing resumes after the entries it
                // already read).
                if levels[parent].descriptor < 0, !reopen(parent, &levels, names: names, open: &open, budget: budget) {
                    names.removeLast(finished.nameCount)
                    discard(from: parent, &levels, &names, open: &open)
                    continue
                }
                // Unsafe: the finished level's name, a NUL-terminated copy, to `removeEmptied`. Safe: its bytes in
                // `names`, copied; valid inside the body.
                let removed = unsafe CString.with(names.span.bytes.extracting(finished.nameStart..<(finished.nameStart + finished.nameCount))) {
                    unsafe removeEmptied(levels[parent].descriptor, $0, device: finished.device, inode: finished.inode)
                }
                if removed { levels[parent].removed += 1 }
                names.removeLast(finished.nameCount)
                continue
            }
            // The entry's name in place, never its 1 KB `d_name` copied.
            // Unsafe: a pointer to the entry's `d_name`. Safe: within the entry (above); NUL-terminated within it.
            let child = unsafe Self.name(of: entry)
            // Unsafe: `child` to `strcmp`. Safe: NUL-terminated; read only during the calls.
            if unsafe strcmp(child, ".") == 0 || strcmp(child, "..") == 0 { continue }
            levels[top].consumed += 1
            let directory = levels[top].descriptor
            // Unsafe: `child` to `unlinkItem`. Safe: as above.
            if unsafe unlinkItem(directory, child) {
                levels[top].removed += 1
                continue
            }
            // A directory (or something that can't be removed): opened to be emptied in its turn.
            // Unsafe: `child` to `openDirectory`. Safe: as above.
            var opened = unsafe openDirectory(directory, child)
            if opened < 0, errno == EMFILE || errno == ENFILE, closeShallowest(below: top, &levels, open: &open) {
                // Unsafe: as above.
                opened = unsafe openDirectory(directory, child)
            }
            guard opened >= 0 else { continue }
            var childInfo = stat()
            guard Sys.fstat(opened, &childInfo) == 0 else {
                Sys.close(opened)
                continue
            }
            let nameStart = names.count
            // Unsafe: the name's bytes, measured and copied. Safe: NUL-terminated, within the entry.
            unsafe names.append(contentsOf: UnsafeRawBufferPointer(start: child, count: strlen(child)))
            levels.append(Level(
                descriptor: opened, nameStart: nameStart, nameCount: names.count - nameStart, device: childInfo.st_dev,
                inode: childInfo.st_ino
            ))
            open += 1
            if !listing(&levels[levels.count - 1]) {
                discard(from: levels.count - 1, &levels, &names, open: &open)
                continue
            }
            while open > budget, closeShallowest(below: levels.count - 1, &levels, open: &open) {}
        }
        close(&levels[0], open: &open)
        return true
    }

    /// `d_name` of a `readdir` entry, in place.
    @inline(__always)
    private static func name(of entry: UnsafeMutablePointer<dirent>) -> UnsafePointer<CChar> {
        // Unsafe: a pointer to the entry's `d_name` field, by its offset. Safe: `dirent` is a C struct whose
        // `d_name` offset `MemoryLayout` reports; the caller's entry is valid, and its name is NUL-terminated there.
        unsafe (UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \dirent.d_name)!).assumingMemoryBound(to: CChar.self)
    }

    /// Starts listing an open level: its flags cleared, made writable, a stream over its descriptor, and the entries
    /// it already kept in this pass skipped. `false` if it can't be listed (still open: the caller closes it).
    private static func listing(_ level: inout Level) -> Bool {
        _ = Sys.fchflags(level.descriptor, 0)
        AccessControlList.remove(from: level.descriptor)
        _ = fchmod(level.descriptor, 0o700)
        Sys.countOther()
        // `fdopendir` takes the descriptor; `closedir` closes it.
        // Unsafe: `fdopendir` returns a stream pointer. Safe: checked for `nil`; kept in the level, which closes it once.
        guard let stream = unsafe fdopendir(level.descriptor) else { return false }
        unsafe level.stream = stream
        // The entries this pass kept come first again (a directory lists in the same order); the removed are gone.
        var skip = level.consumed - level.removed
        level.consumed = level.removed
        while skip > 0 {
            // Unsafe: `readdir` on the stream just made. Safe: open; the entry is used only in this iteration.
            guard let entry = unsafe readdir(stream) else { break }
            // Unsafe: the entry's name to `strcmp`. Safe: NUL-terminated within the entry, valid in this iteration.
            let name = unsafe Self.name(of: entry)
            if unsafe strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { continue }
            skip -= 1
            level.consumed += 1
        }
        return true
    }

    /// Closes a level's descriptor (and stream), keeping its place in its listing.
    private static func close(_ level: inout Level, open: inout Int) {
        guard level.descriptor >= 0 else { return }
        // Unsafe: reads the optional stream pointer, and `closedir` on it. Safe: the level's own stream, open until
        // here, closed once (it closes the descriptor too), and cleared.
        if let stream = unsafe level.stream {
            unsafe Sys.closedir(stream, descriptor: level.descriptor)
        } else {
            Sys.close(level.descriptor)
        }
        unsafe level.stream = nil
        level.descriptor = -1
        if level.nameCount > 0 { open -= 1 }
    }

    /// Closes the shallowest open level other than the top one and those at `limit` or deeper: `false` if none is
    /// open.
    private static func closeShallowest(below limit: Int, _ levels: inout [Level], open: inout Int) -> Bool {
        var index = 1
        while index < limit {
            if levels[index].descriptor >= 0 {
                close(&levels[index], open: &open)
                return true
            }
            index += 1
        }
        return false
    }

    /// Opens level `target` (and any closed level above it on the way, keeping the deepest within the budget) from the
    /// nearest open ancestor, one name at a time, each checked to be the same directory as before. `false` if one
    /// can't be (it's gone, or another directory is there).
    private static func reopen(_ target: Int, _ levels: inout [Level], names: [UInt8], open: inout Int, budget: Int) -> Bool {
        var start = target
        while start > 0, levels[start].descriptor < 0 {
            start -= 1
        }
        guard start < target else { return levels[target].descriptor >= 0 }
        for index in (start + 1)...target {
            let level = levels[index]
            let parent = levels[index - 1].descriptor
            // Unsafe: the level's name, a NUL-terminated copy, to `openat`. Safe: valid inside the body.
            var opened = unsafe CString.with(names.span.bytes.extracting(level.nameStart..<(level.nameStart + level.nameCount))) {
                unsafe Sys.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if opened < 0, errno == EMFILE || errno == ENFILE, closeShallowest(below: index - 1, &levels, open: &open) {
                // Unsafe: as above.
                opened = unsafe CString.with(names.span.bytes.extracting(level.nameStart..<(level.nameStart + level.nameCount))) {
                    unsafe Sys.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
            }
            guard opened >= 0 else { return false }
            var info = stat()
            guard Sys.fstat(opened, &info) == 0, info.st_dev == level.device, info.st_ino == level.inode else {
                Sys.close(opened)
                return false
            }
            levels[index].descriptor = opened
            open += 1
            while open > budget, closeShallowest(below: index, &levels, open: &open) {}
        }
        return true
    }

    /// Gives up on level `index` and everything below it (closed and dropped): its subtree is left where it is.
    private static func discard(from index: Int, _ levels: inout [Level], _ names: inout [UInt8], open: inout Int) {
        while levels.count > index {
            close(&levels[levels.count - 1], open: &open)
            names.removeLast(levels[levels.count - 1].nameCount)
            levels.removeLast()
        }
    }
}
