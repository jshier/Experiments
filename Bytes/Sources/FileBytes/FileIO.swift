#if canImport(Darwin)
public import Darwin
#elseif canImport(Glibc)
public import Glibc
#endif

// Whole files by descriptor, on the calling thread: for command line tools whose launch can't pay for Foundation,
// System, or Dispatch, none of which this module imports. Paths are bytes, as the system has them. What extracts
// archives is `Disk`'s.

/// Why a file couldn't be read, written, or listed.
public enum FileError: Error, Equatable, Sendable {
    /// A system call failed, with this `errno`.
    case system(Int32)
    /// What was to be read is a folder.
    case isDirectory
    /// There's more than the limit the caller gave.
    case limitExceeded
    /// A line is longer than the limit the caller gave.
    case lineTooLong

    /// The `errno` that says the same.
    public var errorNumber: Int32 {
        switch self {
        case let .system(code): code
        case .isDirectory: EISDIR
        case .limitExceeded, .lineTooLong: EFBIG
        }
    }
}

/// Files by path and descriptor.
public enum FileIO {
    // MARK: Paths

    /// Calls `body` with `path` as C has it: ending in a zero. A path with a zero in it names no file, so `body` gets an
    /// empty one, for which every call fails with `ENOENT`.
    // (Specialized where it's called: unspecialized, `Array`'s generic code and what it binds cost swurl's launch 0.3 M instructions.)
    @unsafe @export(implementation)
    public static func withPath<Result>(_ path: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        let text = path.contains(0) ? [0] : path + [0]
        // Unsafe: the bytes as C's characters. Safe: `CChar` is as large and aligned as `UInt8`, the array is never empty,
        // and the pointer is used only inside the closures.
        return text.withUnsafeBufferPointer { bytes in
            unsafe bytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: bytes.count) { unsafe body($0) }
        }
    }

    /// `open(2)`, never inherited by a program this one starts: -1 with `errno` set on failure. The descriptor is the
    /// caller's to close; ``FileDescriptorOwner`` closes itself.
    public static func open(_ path: [UInt8], _ flags: Int32, mode: mode_t = 0o666) -> Int32 {
        // Unsafe: the C string. Safe: it ends in a zero and is valid for the call.
        unsafe withPath(path) { unsafe systemOpen($0, flags | O_CLOEXEC, mode) }
    }

    /// Sees to it that standard input, output, and errors are open: one that's closed leads to `/dev/null` from now on. For a program's first line: otherwise the first file or socket it
    /// opens gets the number, and what it has to say goes there. (Whoever starts programs without them: daemons, `2>&-`.)
    ///
    /// They're for programs that this one starts, too.
    public static func openStandardDescriptors() {
        for descriptor in STDIN_FILENO...STDERR_FILENO where fcntl(descriptor, F_GETFD, 0) == -1 {
            // Unsafe: C's string. Safe: a literal, which ends in a zero. (The lowest free number is this one: those below it are open.)
            _ = unsafe systemOpen("/dev/null", descriptor == STDIN_FILENO ? O_RDONLY : O_WRONLY, 0)
        }
    }

    /// Whether there's something at `path` (at the end of its links).
    public static func exists(_ path: [UInt8]) -> Bool { status(path) != nil }

    /// What tells a file from another, and from itself after someone wrote to it.
    public struct Identity: Equatable, Sendable {
        var device: Int64, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int

        /// The file's size.
        public var byteCount: Int64 { size }

        init(_ status: stat) {
            #if canImport(Darwin)
            let modified = status.st_mtimespec
            #else
            let modified = status.st_mtim
            #endif
            device = Int64(truncatingIfNeeded: status.st_dev)
            inode = UInt64(status.st_ino)
            size = Int64(status.st_size)
            seconds = modified.tv_sec
            nanoseconds = modified.tv_nsec
        }
    }

    /// The regular file at `path`, or `nil` if there's none.
    public static func identity(_ path: [UInt8]) -> Identity? { status(path).flatMap { isRegular($0) ? Identity($0) : nil } }

    /// The regular file `descriptor` leads to, or `nil` if it's something else.
    public static func identity(_ descriptor: Int32) -> Identity? { status(descriptor).flatMap { isRegular($0) ? Identity($0) : nil } }

    /// What was at a path when something was read from it, for whoever keeps that and has to know whether it would be read the same again.
    ///
    /// A file is another once it was written to, even if its size and time were put back, and once who may read it was changed. (So it is by a new name or another link: then
    /// it's read once more for nothing.) A folder is another once an entry has come, gone, or got another name, not once one was written to. What's neither, such as a pipe,
    /// is told only from others.
    public struct Version: Equatable, Sendable {
        private let kind: mode_t, device: Int64, inode: UInt64
        /// `nil` for what's neither a file nor a folder: its times change as it's read.
        private let contents: Contents?

        private struct Contents: Equatable, Sendable {
            let identity: Identity, seconds: Int, nanoseconds: Int
        }

        init(_ status: stat) {
            kind = status.st_mode & S_IFMT
            device = Int64(truncatingIfNeeded: status.st_dev)
            inode = UInt64(status.st_ino)
            #if canImport(Darwin)
            let changed = status.st_ctimespec
            #else
            let changed = status.st_ctim
            #endif
            contents = kind == S_IFREG || kind == S_IFDIR ? Contents(identity: Identity(status), seconds: changed.tv_sec, nanoseconds: changed.tv_nsec) : nil
        }
    }

    /// What's at `path`, whatever it is, or `nil` if there's nothing.
    public static func version(_ path: [UInt8]) -> Version? { status(path).map(Version.init) }

    /// What `descriptor`, opened at `path`, leads to: for a tenth of what asking by the path costs, if it's a file.
    ///
    /// (A pipe is asked for by the path: `/dev/fd/3` says something else of it than the pipe itself. Another put there since it was opened would be taken for it.)
    public static func version(_ descriptor: Int32, openedAt path: [UInt8]) -> Version? {
        guard let status = status(descriptor), isRegular(status) else { return version(path) }
        return Version(status)
    }

    /// Whether `descriptor` is a regular file: not a pipe, a device, a socket, or a folder.
    public static func isRegular(_ descriptor: Int32) -> Bool { status(descriptor).map(isRegular) ?? false }

    private static func isRegular(_ status: stat) -> Bool { status.st_mode & S_IFMT == S_IFREG }

    private static func status(_ path: [UInt8]) -> stat? {
        var status = stat()
        // Unsafe: `stat` reads the path and fills the structure. Safe: both are valid for the call.
        return unsafe withPath(path) { unsafe stat($0, &status) } == 0 ? status : nil
    }

    private static func status(_ descriptor: Int32) -> stat? {
        var status = stat()
        // Unsafe: `fstat` fills the structure. Safe: it's valid for the call.
        return unsafe fstat(descriptor, &status) == 0 ? status : nil
    }

    // MARK: Reading

    /// Appends all that's left of `descriptor` to `output`. A descriptor that doesn't block and has nothing yet fails with
    /// `EAGAIN`.
    ///
    /// - Parameters:
    ///   - limit: The most bytes there may be. No more than one past it is read.
    ///   - maximumLineByteCount: The longest a line may get before its line feed is read: what stops a file without any. (A longer one that's read whole
    ///     in one piece, line feed included, passes.)
    /// - Throws: ``FileError``. `output` then has what came before: after ``FileError/limitExceeded`` the first `limit`
    ///   bytes, after ``FileError/lineTooLong`` the lines before that one.
    public static func readAll(
        _ descriptor: Int32, limit: Int = .max, maximumLineByteCount: Int = .max, into output: inout [UInt8]
    ) throws(FileError) {
        guard let status = status(descriptor) else { throw .system(errno) }
        guard status.st_mode & S_IFMT != S_IFDIR else { throw .isDirectory }
        // (A file that says it's empty may be one the system makes up as it's read.)
        let isSized = isRegular(status) && status.st_size > 0
        // A byte more than the file has, so that one read finds its end too; a hostile size reserves little.
        var room = isSized ? Int(min(status.st_size, 1 << 26)) + 1 : 16 << 10
        let first = output.count
        var lineStart = first
        while true {
            let start = output.count
            // One past the limit tells more from enough.
            let left = limit - (start - first)
            if left < room { room = left + 1 }
            var failure: Int32 = 0
            output.append(addingCapacity: room) { output in
                unsafe output.withUnsafeMutableBufferPointer { buffer, initialized in
                    var count = 0
                    // Unsafe: reads into the free room. Safe: at most as much as there is, and only what was read counts.
                    repeat { count = unsafe systemRead(descriptor, buffer.baseAddress! + initialized, room) } while count < 0 && errno == EINTR
                    if count < 0 { failure = errno } else { initialized += count }
                }
            }
            guard failure == 0 else { throw .system(failure) }
            let count = output.count - start
            if count == 0 { return }
            if maximumLineByteCount != .max {
                // From the end: the last line that ended is where the one at hand starts.
                var position = output.count
                while position > start, output[position - 1] != 0x0A { position -= 1 }
                if position > start { lineStart = position }
                if output.count - lineStart > maximumLineByteCount {
                    output.removeSubrange(lineStart...)
                    throw .lineTooLong
                }
            }
            if count > left {
                output.removeLast(count - left)
                throw .limitExceeded
            }
            if isSized, count < room { return }
            // (The system reads less than 2 GB at once.)
            room = min(max(16 << 10, output.count - first), 1 << 30)
        }
    }

    /// The contents of the file at `path`.
    ///
    /// - Parameter limit: The most bytes there may be. No more than one past it is read.
    /// - Throws: ``FileError``.
    public static func contents(of path: [UInt8], limit: Int = .max) throws(FileError) -> [UInt8] {
        let file = try FileDescriptorOwner(opening: path, O_RDONLY)
        var contents: [UInt8] = []
        try readAll(file.descriptor, limit: limit, into: &contents)
        return contents
    }

    // MARK: Writing

    /// Writes all of `bytes`: goes on after a short write or an interruption, and waits for a descriptor that doesn't block
    /// until it takes more.
    ///
    /// - Returns: 0, or the `errno` of the write that failed.
    @discardableResult
    public static func writeAll(_ descriptor: Int32, _ bytes: RawSpan) -> Int32 {
        var written = 0
        while written < bytes.byteCount {
            // Unsafe: `write` reads the bytes past `written`. Safe: they're within the span, valid for the call.
            let count = bytes.withUnsafeBytes { unsafe systemWrite(descriptor, $0.baseAddress! + written, $0.count - written) }
            if count > 0 {
                written += count
                continue
            }
            let failure = count < 0 ? errno : EIO
            if failure == EAGAIN {
                var entry = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                // Unsafe: one entry. Safe: its count is 1. (An interruption or an error shows in the next write.)
                _ = unsafe poll(&entry, 1, -1)
            } else if failure != EINTR {
                return failure
            }
        }
        return 0
    }

    /// Replaces the file at `path`, all at once: `contents` go to a new file in its folder, with its permissions, which then
    /// gets its name. One that isn't there is made first, by the umask's permissions; what isn't a regular file (a pipe, a
    /// terminal) is written to. A symbolic link is itself replaced, not what it leads to.
    ///
    /// - Throws: ``FileError/system(_:)``, the old file untouched.
    public static func replace(_ path: [UInt8], with contents: RawSpan) throws(FileError) {
        let original = try FileDescriptorOwner(opening: path, O_WRONLY | O_APPEND | O_CREAT)
        guard let status = status(original.descriptor), isRegular(status) else {
            let failure = writeAll(original.descriptor, contents)
            guard failure == 0 else { throw .system(failure) }
            return try original.close()
        }
        try? original.close()

        var temporary = Array(path[..<((path.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1)])
        let letters: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        for _ in 0..<40 {
            // Unsafe: a constant's bytes. Safe: it has 62.
            temporary.append(unsafe letters.utf8Start[Int.random(in: 0..<62)])
        }
        temporary += [0x2E, 0x74, 0x6D, 0x70] // .tmp
        let file = try FileDescriptorOwner(opening: temporary, O_WRONLY | O_CREAT | O_EXCL, mode: 0o600)
        // Not the permissions of another user's file on one that's now ours; a failure leaves it private.
        if status.st_uid == geteuid() { _ = fchmod(file.descriptor, status.st_mode & 0o7777) }
        var failure = writeAll(file.descriptor, contents)
        do { try file.close() } catch { if failure == 0 { failure = error.errorNumber } }
        // Unsafe: C strings. Safe: both end in a zero and are valid for the call.
        if failure == 0, unsafe withPath(temporary, { from in unsafe withPath(path) { unsafe rename(from, $0) } }) != 0 { failure = errno }
        guard failure != 0 else { return }
        // Unsafe and safe: as above.
        _ = unsafe withPath(temporary) { unsafe unlink($0) }
        throw .system(failure)
    }

    // MARK: Folders

    /// Calls `body` with the name of each entry of the folder at `path`, in the system's order, `.` and `..` among them,
    /// until it returns `false`.
    ///
    /// - Throws: ``FileError/system(_:)`` if the folder can't be read, or not to its end.
    public static func forEachEntry(of path: [UInt8], _ body: (RawSpan) -> Bool) throws(FileError) {
        // Unsafe: `opendir` returns a stream. Safe: checked for `nil`, and closed once, at the end.
        guard let stream = unsafe withPath(path, { unsafe opendir($0) }) else { throw .system(errno) }
        defer { unsafe _ = closedir(stream) }
        while true {
            errno = 0
            // Unsafe: the entry is the stream's until the next is read. Safe: used only in this turn.
            guard let entry = unsafe readdir(stream) else {
                if errno != 0 { throw .system(errno) }
                return
            }
            // Unsafe: the name's bytes. Safe: they end in a zero, inside the structure copied for the closure.
            let goesOn = unsafe withUnsafeBytes(of: entry.pointee.d_name) { name in
                unsafe body(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: name.prefix { $0 != 0 })))
            }
            guard goesOn else { return }
        }
    }
}

/// A descriptor that closes itself at the end of its life, on every path.
public struct FileDescriptorOwner: ~Copyable, Sendable {
    public let descriptor: Int32
    /// Whether it's closed at the end: not standard input, output, and error, which are the program's.
    public let isOwned: Bool

    /// Takes over `descriptor`, which nobody else closes.
    public init(owning descriptor: Int32) {
        self.descriptor = descriptor
        isOwned = true
    }

    /// A descriptor that stays open: a standard stream, for `-` where a file's name could be.
    public init(borrowing descriptor: Int32) {
        self.descriptor = descriptor
        isOwned = false
    }

    /// Opens the file at `path`, never inherited by a program this one starts.
    ///
    /// - Throws: ``FileError/system(_:)``.
    public init(opening path: [UInt8], _ flags: Int32, mode: mode_t = 0o666) throws(FileError) {
        let descriptor = FileIO.open(path, flags, mode: mode)
        guard descriptor >= 0 else { throw .system(errno) }
        self.init(owning: descriptor)
    }

    deinit { if isOwned { _ = systemClose(descriptor) } }

    /// Closes it now, for what's told only then (a network file system's failed writes).
    ///
    /// - Throws: ``FileError/system(_:)``. It's closed in any case.
    public consuming func close() throws(FileError) {
        let descriptor = descriptor, isOwned = isOwned
        discard self
        if isOwned, systemClose(descriptor) != 0 { throw .system(errno) }
    }
}

// The system's functions, under names that members called the same don't hide.

private func systemOpen(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
    // Unsafe: C reads the path. Safe: the caller's ends in a zero.
    unsafe open(path, flags, mode)
}

private func systemRead(_ descriptor: Int32, _ room: UnsafeMutablePointer<UInt8>, _ count: Int) -> Int {
    // Unsafe: C writes to `room`. Safe: the caller has `count` bytes there.
    unsafe read(descriptor, room, count)
}

private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    // Unsafe: C reads the bytes. Safe: the caller has `count` there.
    unsafe write(descriptor, bytes, count)
}

private func systemClose(_ descriptor: Int32) -> Int32 { close(descriptor) }
