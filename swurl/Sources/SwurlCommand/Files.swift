import Darwin

/// Writes all of `bytes`; `false` with `errno` when it can't.
@discardableResult
func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    // Unsafe: `write` reads the array. Safe: never past its count.
    bytes.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let count = unsafe write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {
                    var entry = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    // Unsafe: one entry. Safe: its count is 1.
                    _ = unsafe poll(&entry, 1, -1)
                    continue
                }
                return false
            }
            offset += count
        }
        return true
    }
}

/// `open` with a path in bytes.
func openFile(_ path: [UInt8], _ flags: Int32, _ mode: mode_t = 0o666) -> Int32 {
    unsafe withPath(path) { unsafe open($0, flags, mode) }
}

/// Calls `body` with `path` as C has it. A path with a zero byte can't be one: `body` gets an empty one, which no file has.
@unsafe func withPath<Result>(_ path: [UInt8], _ body: (UnsafePointer<CChar>) -> Result) -> Result {
    let text = path.contains(0) ? [0] : path.map(CChar.init(bitPattern:)) + [0]
    // Unsafe: the C string is read for the call. Safe: it ends in a zero.
    return text.withUnsafeBufferPointer { unsafe body($0.baseAddress!) }
}

/// The directories of `path` made, those that aren't there.
///
/// - Returns: `false` with `errno` when one can't be.
func createDirectories(of path: [UInt8]) -> Bool {
    for (index, byte) in path.enumerated() where byte == UInt8(ascii: "/") && index > 0 {
        let failed = unsafe withPath(Array(path[..<index])) { unsafe mkdir($0, 0o750) } != 0
        // One that's there already is what's wanted; one that can't be made for another reason may still exist
        // (a read-only parent), which the next step finds out.
        if failed, errno != EEXIST, errno != EACCES, errno != EROFS, errno != EISDIR { return false }
    }
    return true
}

/// Everything `descriptor` has, or `nil` with `errno`: `EFBIG` for more than `maximumByteCount`.
func readToEnd(_ descriptor: Int32, maximumByteCount: Int) -> [UInt8]? {
    var bytes: [UInt8] = []
    var failed = false
    while true {
        // (The system reads less than 2 GB at once.)
        let room = Swift.min(Swift.max(64 << 10, bytes.count), 1 << 30)
        let before = bytes.count
        bytes.append(addingCapacity: room) { output in
            unsafe output.withUnsafeMutableBufferPointer { buffer, initialized in
                var count = 0
                // Unsafe: reads into the free space. Safe: no more than there is, and only what was read is counted.
                repeat { count = unsafe read(descriptor, buffer.baseAddress! + initialized, buffer.count - initialized) } while count < 0 && errno == EINTR
                failed = count < 0
                initialized += Swift.max(count, 0)
            }
        }
        if failed { return nil }
        if bytes.count == before { return bytes }
        guard bytes.count <= maximumByteCount else {
            errno = EFBIG
            return nil
        }
    }
}

/// A file's contents, `-` being standard input; `nil` with `errno`.
///
/// - Parameter maximumByteCount: More is an error: the files options name are text someone wrote, and `/dev/zero` has no end.
func contents(of path: [UInt8], maximumByteCount: Int = 64 << 20) -> [UInt8]? {
    if path == [UInt8(ascii: "-")] { return readToEnd(STDIN_FILENO, maximumByteCount: maximumByteCount) }
    let descriptor = openFile(path, O_RDONLY)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    return readToEnd(descriptor, maximumByteCount: maximumByteCount)
}

func errorText(_ code: Int32) -> String {
    // Unsafe: C's text for the code. Safe: it always has one, copied before another call could change it.
    unsafe String(cString: strerror(code))
}
