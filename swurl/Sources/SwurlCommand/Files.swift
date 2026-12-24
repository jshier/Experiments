import Darwin
import FileBytes

/// Writes all of `bytes`; `false` with `errno` when it can't.
@discardableResult
func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    let failure = FileIO.writeAll(descriptor, bytes.span.bytes)
    errno = failure
    return failure == 0
}

/// The directories of `path` made, those that aren't there.
///
/// - Returns: `false` with `errno` when one can't be.
func createDirectories(of path: [UInt8]) -> Bool {
    for (index, byte) in path.enumerated() where byte == UInt8(ascii: "/") && index > 0 {
        let failed = unsafe FileIO.withPath(Array(path[..<index])) { unsafe mkdir($0, 0o750) } != 0
        // One that's there already is what's wanted; one that can't be made for another reason may still exist
        // (a read-only parent), which the next step finds out.
        if failed, errno != EEXIST, errno != EACCES, errno != EROFS, errno != EISDIR { return false }
    }
    return true
}

/// A file's contents, `-` being standard input; `nil` with `errno`: `EFBIG` for more than `maximumByteCount`.
///
/// - Parameter maximumByteCount: More is an error: the files options name are text someone wrote, and `/dev/zero` has no end.
func contents(of path: [UInt8], maximumByteCount: Int = 64 << 20) -> [UInt8]? {
    do throws(FileError) {
        guard path == [UInt8(ascii: "-")] else { return try FileIO.contents(of: path, limit: maximumByteCount) }
        var contents: [UInt8] = []
        try FileIO.readAll(STDIN_FILENO, limit: maximumByteCount, into: &contents)
        return contents
    } catch {
        errno = error.errorNumber
        return nil
    }
}

func errorText(_ code: Int32) -> String {
    // Unsafe: C's text for the code. Safe: it always has one, copied before another call could change it.
    unsafe String(cString: strerror(code))
}
