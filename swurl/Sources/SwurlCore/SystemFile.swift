internal import Bytes
internal import Darwin

/// Files by descriptor, for the cookie jar and forms: paths are bytes.
package enum SystemFile {
    /// `open(2)`: -1 with `errno` set on failure (`ENOENT` for a path with a NUL, which names no file).
    static func open(_ path: [UInt8], _ flags: Int32, mode: mode_t = 0) -> Int32 {
        // Safe: `path` is NUL-terminated and valid for the call.
        unsafe withCPath(path) { path in unsafe Darwin.open(path, flags, mode) }
    }

    /// Calls `body` with `path` NUL-terminated, or returns -1 with `ENOENT`.
    static func withCPath(_ path: [UInt8], _ body: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        guard !path.contains(0) else {
            errno = ENOENT
            return -1
        }
        // Safe: the pointer is used only inside the closures, and CChar is as large and aligned as UInt8.
        return (path + [0]).withUnsafeBufferPointer { bytes in
            unsafe bytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: bytes.count) { unsafe body($0) }
        }
    }

    package static func exists(_ path: [UInt8]) -> Bool {
        var status = stat()
        // Safe: `path` is NUL-terminated and valid for the call, and `status` is one to fill.
        return unsafe withCPath(path) { unsafe stat($0, &status) } == 0
    }

    /// What tells a file from another, and from itself after someone wrote to it.
    struct Identity: Equatable {
        var device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int
    }

    /// The regular file at `path`, or nil if there's none.
    static func identity(_ path: [UInt8]) -> Identity? {
        var status = stat()
        // Safe: `path` is NUL-terminated and valid for the call, and `status` is one to fill.
        guard unsafe withCPath(path, { unsafe stat($0, &status) }) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        return Identity(device: status.st_dev, inode: status.st_ino, size: status.st_size, seconds: status.st_mtimespec.tv_sec, nanoseconds: status.st_mtimespec.tv_nsec)
    }

    /// Reads `descriptor` to its end; stops at a line longer than `maximumLineByteCount`, or past `maximumByteCount`.
    static func readAll(_ descriptor: Int32, maximumLineByteCount: Int = .max, maximumByteCount: Int = .max, into output: inout [UInt8]) -> CookieJar.LoadResult {
        var status = stat()
        // Safe: `status` outlives the call.
        guard unsafe fstat(descriptor, &status) == 0 else { return .failed(errno) }
        guard status.st_mode & S_IFMT != S_IFDIR else { return .isDirectory }
        let isRegular = status.st_mode & S_IFMT == S_IFREG
        // A byte more than the file has, so that one read finds its end too; a hostile size reserves little.
        var room = isRegular ? min(max(Int(status.st_size), 0), 1 << 26) &+ 1 : 16384
        var lineStart = 0
        while true {
            let start = output.count
            output.append(contentsOf: repeatElement(0, count: room))
            var count = 0
            repeat {
                // Safe: at most the `room` bytes just appended are written.
                count = output.withUnsafeMutableBytes { unsafe read(descriptor, $0.baseAddress! + start, room) }
            } while count < 0 && errno == EINTR
            let failure = errno
            output.removeLast(room &- max(count, 0))
            if count < 0 { return .failed(failure) }
            if count == 0 { return .loaded }
            if maximumLineByteCount != .max {
                if let newline = output[start...].lastIndex(of: 0x0A) { lineStart = newline &+ 1 }
                if output.count &- lineStart > maximumLineByteCount {
                    output.removeSubrange(lineStart...)
                    return .lineTooLong
                }
            }
            if isRegular && count < room || output.count > maximumByteCount { return .loaded }
            // (The system reads less than 2 GB at once.)
            room = min(max(16384, output.count), 1 << 30)
        }
    }

    /// Writes all of `contents`; `false` with `errno` set on failure.
    static func writeAll(_ descriptor: Int32, _ contents: [UInt8]) -> Bool {
        var written = 0
        while written < contents.count {
            // Safe: the pointer is used only for the call, within the array's bounds.
            let count = contents.withUnsafeBytes { bytes in
                unsafe write(descriptor, bytes.baseAddress! + written, bytes.count &- written)
            }
            if count > 0 { written &+= count } else if count == 0 || errno != EINTR { return false }
        }
        return true
    }

    /// Replaces the file at `path`, all at once: `contents` go to a new file in its folder, which gets its name. One that
    /// isn't there is made first, by the umask's permissions; what isn't a regular file is written to.
    ///
    /// `false` with `errno` set on failure, the old file untouched.
    static func replace(_ path: [UInt8], with contents: [UInt8]) -> Bool {
        let original = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, mode: 0o666)
        guard original >= 0 else { return false }
        var status = stat()
        // Safe: `status` outlives the call.
        guard unsafe fstat(original, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            return finish(original, writeAll(original, contents))
        }
        close(original)

        var temporary = Array(path[..<((path.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1)])
        temporary.append(randomLettersAndDigits: 40)
        temporary.append(text: ".tmp")
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode: 0o600)
        guard descriptor >= 0 else { return false }
        // Not the permissions of another user's file on one that's now ours; a failure leaves it private.
        if status.st_uid == geteuid() { fchmod(descriptor, status.st_mode & 0o7777) }
        var isDone = finish(descriptor, writeAll(descriptor, contents))
        if isDone {
            // Safe: both paths are NUL-terminated and valid for the call.
            isDone = unsafe withCPath(temporary) { from in unsafe withCPath(path) { to in unsafe rename(from, to) } } == 0
        }
        if !isDone {
            let failure = errno
            // Safe: as above.
            _ = unsafe withCPath(temporary) { unsafe unlink($0) }
            errno = failure
        }
        return isDone
    }

    /// Closes `descriptor`; `false` with the first failure's `errno`.
    private static func finish(_ descriptor: Int32, _ isWritten: Bool) -> Bool {
        let failure = errno
        let isClosed = close(descriptor) == 0
        if !isWritten { errno = failure }
        return isWritten && isClosed
    }
}

extension [UInt8] {
    mutating func append(text: StaticString) { append(copying: text.bytes) }

    mutating func append(decimal value: Int) {
        if value < 0 { append(UInt8(ascii: "-")) }
        var rest = value.magnitude
        let start = count
        repeat {
            append(UInt8(ascii: "0") &+ UInt8(truncatingIfNeeded: rest % 10))
            rest /= 10
        } while rest > 0
        self[start...].reverse()
    }

    /// Letters and digits, each as likely, from the system's generator.
    mutating func append(randomLettersAndDigits count: Int) {
        for _ in 0..<count {
            let number = UInt8.random(in: 0..<62)
            append(number < 26 ? UInt8(ascii: "A") &+ number : number < 52 ? UInt8(ascii: "a") &+ number &- 26 : UInt8(ascii: "0") &+ number &- 52)
        }
    }
}
